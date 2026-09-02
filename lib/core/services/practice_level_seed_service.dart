import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:flutter/foundation.dart';
import '../constants/app_constants.dart';
import '../enums/app_enums.dart';
import '../../data/models/topology_model.dart';
import '../utils/device_ports.dart';
import '../../features/topology/services/cable_rules.dart';

/// Free Practice Level Bootstrapping Service for VirtuaNetLab
///
/// Executed during application launch in `main.dart`, mirroring
/// [AdminSeedService]'s check-then-create pattern: query whether any
/// published Free Practice level already exists, and only write the
/// starter set if none do. Without this, a fresh (or newly cleared)
/// Firestore project has no practice levels at all — the Free Practice
/// screen stays permanently empty until a lecturer manually authors levels
/// one at a time through the canvas.
///
/// Each seeded level gets a real solution topology, not just title text —
/// `TopologyGrader` needs one to grade against, so a level without one would
/// show up on the list but silently fail every Check Connection with
/// "answer key isn't set up yet."
/// What a seeding run actually did — returned rather than swallowed so the
/// caller can tell "nothing to do" apart from "every write was rejected",
/// which previously looked identical (an empty Free Practice list).
class PracticeSeedOutcome {
  final int seededCount;

  /// First failure encountered, verbatim. Surfaced in the UI because the
  /// realistic causes (Firestore rules rejecting the write, a missing
  /// index) are invisible from inside the app otherwise.
  final String? error;

  const PracticeSeedOutcome({this.seededCount = 0, this.error});

  bool get seededAnything => seededCount > 0;
}

abstract class IPracticeLevelSeedService {
  Future<PracticeSeedOutcome> bootstrapPracticeLevels();
}

class PracticeLevelSeedService implements IPracticeLevelSeedService {
  final FirebaseFirestore _firestore;

  PracticeLevelSeedService({FirebaseFirestore? firestore})
    : _firestore = firestore ?? FirebaseFirestore.instance;

  static String docIdForLevel(int practiceLevel) =>
      'practice_seed_level_$practiceLevel';

  /// Bumped whenever `_starterLevels` changes in a way already-seeded
  /// databases need to pick up.
  ///
  /// The original check was "does this doc exist? then skip", which made the
  /// starter set effectively write-once: the four levels seeded on day one
  /// could never be corrected or extended, because every later run saw them
  /// and did nothing. Version 2 renamed the levels (dropping the redundant
  /// "Level N:" title prefix) and grew the set from 4 to 16, none of which
  /// would have reached an existing project. Version 3 grew the set again,
  /// to 20, and restored the original levels 1–4 that version 2 had
  /// renamed out from under students mid-progression.
  static const int seedVersion = 6;

  /// Marks a level as still being the untouched seeded copy. A level whose
  /// `authorUid` is anything else has been taken over by a real lecturer
  /// through the authoring tab, and is never overwritten by a version bump —
  /// their edits outrank the starter data.
  static const String seedAuthorUid = 'system_seed';

  /// Records which [seedVersion] a project has fully applied.
  ///
  /// Lives in the exercises collection but can never surface as one: the
  /// student-facing query filters on `isPublished == true` and
  /// `practiceLevel > 0`, and this document carries neither field.
  static const String seedMetaDocId = 'practice_seed_meta';

  @override
  Future<PracticeSeedOutcome> bootstrapPracticeLevels() async {
    var seeded = 0;
    String? firstError;

    final metaRef = _firestore
        .collection(AppConstants.exercisesCollection)
        .doc(seedMetaDocId);

    // Fast path. Now that this runs on every session rather than only
    // against an empty database, the overwhelmingly common outcome is
    // "nothing to do" — and paying one read to establish that beats paying
    // one per level, every session, for every student.
    try {
      final meta = await metaRef.get();
      if ((meta.data()?['seedVersion'] as num?)?.toInt() == seedVersion) {
        return const PracticeSeedOutcome();
      }
    } catch (e) {
      // Fall through to the per-level checks below, which are the real
      // source of truth — a missing or unreadable marker must never be the
      // thing that stops the curriculum being installed.
      debugPrint('PracticeLevelSeedService: seed marker unreadable: $e');
    }

    for (final level in _starterLevels) {
      try {
        // A direct document read by id, NOT a query.
        //
        // This previously used `where(isPublished ==) + where(practiceLevel
        // ==)`. Since each level is written to a deterministic doc id
        // anyway, fetching that id is strictly simpler and removes the
        // whole class of query-time failures (composite-index
        // requirements, index-merge edge cases) from the one code path
        // whose entire job is to make the app work on an empty database.
        // It also reads correctly when the collection doesn't exist yet.
        final ref = _firestore
            .collection(AppConstants.exercisesCollection)
            .doc(docIdForLevel(level.practiceLevel));

        final snap = await ref.get();
        if (snap.exists && !_needsRewrite(snap.data())) continue;

        await _writeLevel(level);
        seeded++;
      } catch (e) {
        // One level failing shouldn't stop the others in this same run —
        // each is independently retried next time regardless.
        firstError ??= e.toString();
        debugPrint(
          'PracticeLevelSeedService: failed to seed level '
          '${level.practiceLevel}: $e',
        );
      }
    }

    // Only mark the version applied if every level landed. A partial run
    // that stamped the marker anyway would make the next session take the
    // fast path above and skip the levels that failed, stranding them.
    if (firstError == null) {
      try {
        await metaRef.set({
          'seedVersion': seedVersion,
          'levelCount': _starterLevels.length,
          'updatedAt': DateTime.now().toIso8601String(),
        });
      } catch (e) {
        // Costs a redundant re-check next session, nothing more.
        debugPrint('PracticeLevelSeedService: could not write marker: $e');
      }
    }

    return PracticeSeedOutcome(seededCount: seeded, error: firstError);
  }

  /// Whether an already-present level document should be refreshed from the
  /// current starter data. Public behaviour, private helper: exposed to tests
  /// through [shouldRewriteExistingLevel].
  static bool _needsRewrite(Map<String, dynamic>? data) {
    // A lecturer has adopted this level — leave their version alone.
    if (data?['authorUid'] != seedAuthorUid) return false;

    // Absent on everything written before versioning existed, which is
    // exactly the generation that needs rewriting.
    final existing = (data?['seedVersion'] as num?)?.toInt() ?? 1;
    return existing < seedVersion;
  }

  /// Test hook for [_needsRewrite] — the upgrade rules decide whether a
  /// student's existing levels get corrected or silently stay stale, which is
  /// worth asserting directly rather than only through a live Firestore.
  static bool shouldRewriteExistingLevel(Map<String, dynamic>? data) =>
      _needsRewrite(data);

  Future<void> _writeLevel(_SeedLevel level) async {
    final now = DateTime.now();

    // Deterministic id, not auto-generated: makes this an idempotent upsert
    // in its own right, as a second line of defence if the existence check
    // above ever raced with another seed/authoring write.
    final exerciseRef = _firestore
        .collection(AppConstants.exercisesCollection)
        .doc(docIdForLevel(level.practiceLevel));
    final solutionTopologyId = '${exerciseRef.id}_solution';

    final solution = TopologyModel(
      topologyId: solutionTopologyId,
      ownerUid: 'system_seed',
      name: '${level.title} — Solution',
      nodes: level.nodes,
      edges: level.edges,
      createdAt: now,
      updatedAt: now,
    );

    await _firestore
        .collection(AppConstants.topologiesCollection)
        .doc(solutionTopologyId)
        .set(solution.toJson());

    await exerciseRef.set({
      'exerciseId': exerciseRef.id,
      'title': level.title,
      'description': level.description,
      'categoryId': 'free_practice',
      'courseTitle': 'Free Practice',
      'exerciseType': 'switching',
      'difficulty': level.difficulty.name,
      'maxScore': 100,
      'initialTopologyId': '',
      'practiceLevel': level.practiceLevel,
      'authorUid': seedAuthorUid,
      'seedVersion': seedVersion,
      'isPublished': true,
      'createdAt': now.toIso8601String(),
      'updatedAt': now.toIso8601String(),
    });

    await exerciseRef.collection('private').doc('solution_key').set({
      'solutionTopologyId': solutionTopologyId,
      // Empty means "grade whatever the answer key configures" — the
      // criteria map is an opt-out, not an opt-in (see ConfigGrader). Levels
      // 1-20 configure nothing and so stay graded on cabling alone; 21 and up
      // carry addressing, VLANs and ACLs and are graded on them.
      'targetCriteria': const <String, dynamic>{},
      'updatedAt': now.toIso8601String(),
    });
  }

  /// The solution topology each starter level would write, without touching
  /// Firestore. `_starterLevels` is private to this file (as it should be —
  /// it's seed data, not part of this service's API), so this is the hook
  /// tests use to check it's well-formed: e.g. that `TopologyGrader` would
  /// actually pass a canvas built to spec, which a typo'd node id in an edge
  /// would silently fail on the first student who tried that level.
  /// The curriculum's shape — level number and title per starter level, in
  /// order. Lets tests assert the progression is contiguous and that titles
  /// don't re-state the level number the UI already renders as a badge.
  static List<({int level, String title})> starterLevelSummariesForTest() {
    return _starterLevels
        .map((level) => (level: level.practiceLevel, title: level.title))
        .toList();
  }

  static List<TopologyModel> starterSolutionTopologiesForTest() {
    final now = DateTime.now();
    return _starterLevels
        .map(
          (level) => TopologyModel(
            topologyId: 'test_${level.practiceLevel}',
            ownerUid: 'system_seed',
            name: level.title,
            nodes: level.nodes,
            edges: level.edges,
            createdAt: now,
            updatedAt: now,
          ),
        )
        .toList();
  }
}

class _SeedLevel {
  final int practiceLevel;
  final String title;
  final String description;
  final DifficultyLevel difficulty;
  final List<DeviceNode> nodes;
  final List<CableEdge> edges;

  _SeedLevel({
    required this.practiceLevel,
    required this.title,
    required this.description,
    required this.difficulty,
    required this.nodes,
    required List<_Link> links,
  }) : edges = _allocatePorts(nodes, links);
}

/// A cable in a seed level, written as "these two devices, over this medium".
///
/// Which physical port each end lands on is allocated by [_allocatePorts]
/// rather than written out here — a level author cares that Switch1 uplinks to
/// Router1, not that it happens to be the switch's fourth port.
class _Link {
  const _Link(
    this.edgeId,
    this.from,
    this.to, {
    this.cableType,
    this.fromPort,
    this.toPort,
  });

  final String edgeId;
  final String from;
  final String to;

  /// Named ports, for the desk levels where *which socket* is the whole
  /// answer. Null on network links, where the next free port is fine and the
  /// grader never looks at interface names anyway.
  final String? fromPort;
  final String? toPort;

  /// Fiber or serial where the level is teaching the medium; null for copper,
  /// where the pinout follows from what is at each end and is filled in by
  /// [_allocatePorts] rather than written out per level.
  final String? cableType;
}

/// Turns [links] into real cables, giving each end the next free port on its
/// device.
///
/// Every seed edge used to be written as eth0-to-eth0, which meant an answer
/// key for a five-cable switch had five cables in the same socket -- a build
/// the canvas now refuses to let a student make, and one the segment model
/// reads as a single port. Allocating ports here keeps every answer key to the
/// same physical rules the student is held to.
List<CableEdge> _allocatePorts(List<DeviceNode> nodes, List<_Link> links) {
  final portsByNode = {for (final n in nodes) n.nodeId: n.interfaces};
  final nextFree = <String, int>{};

  String take(String nodeId, String edgeId) {
    final ports = portsByNode[nodeId];
    assert(ports != null, 'Seed link $edgeId references unknown node $nodeId');
    final index = nextFree[nodeId] ?? 0;
    nextFree[nodeId] = index + 1;
    assert(
      ports == null || index < ports.length,
      'Seed link $edgeId needs port ${index + 1} on $nodeId, which only has '
      '${ports.length} -- raise the port count in device_ports.dart or use '
      'another device.',
    );
    return (ports == null || index >= ports.length)
        ? 'eth$index'
        : ports[index].name;
  }

  final typeById = {for (final n in nodes) n.nodeId: n.type};

  /// Copper links get the pinout their two ends call for — straight-through
  /// into a switch, crossover between like devices — so no level author has
  /// to remember the rule, and no answer key can quietly contradict the one
  /// the student is graded against.
  String cableFor(_Link link) {
    if (link.cableType != null) return link.cableType!;
    final from = typeById[link.from];
    final to = typeById[link.to];
    if (from == null || to == null) return cableStraightThrough;
    return expectedCopperCable(from, to);
  }

  return [
    for (final link in links)
      CableEdge(
        edgeId: link.edgeId,
        sourceNodeId: link.from,
        sourceInterface: link.fromPort ?? take(link.from, link.edgeId),
        targetNodeId: link.to,
        targetInterface: link.toPort ?? take(link.to, link.edgeId),
        cableType: cableFor(link),
      ),
  ];
}

DeviceNode _node(String id, String label, DeviceType type, double x, double y) {
  return DeviceNode(
    nodeId: id,
    label: label,
    type: type,
    model: 'Generic',
    position: Position(x: x, y: y),
    interfaces: defaultInterfacesFor(type),
  );
}

_Link _link(String id, String from, String to, {String? cableType}) =>
    _Link(id, from, to, cableType: cableType);

/// A peripheral plugged into a named socket on the tower.
_Link _plug(String id, String from, String fromPort, String to, String toPort) =>
    _Link(id, from, to, fromPort: fromPort, toPort: toPort);

/// A seed node with some of its ports configured, for a level whose answer key
/// grades configuration and not just cabling.
///
/// [ports] maps a port index to the settings the key expects on it; every other
/// port keeps its default (no address, administratively up, untagged). Port
/// indexes match the order [_allocatePorts] hands them out, which is the order
/// the level's links are written in — so a router's first link is eth0, its
/// second eth1, and the addresses here have to follow that order.
DeviceNode _cfgNode(
  String id,
  String label,
  DeviceType type,
  double x,
  double y, {
  Map<int, InterfaceConfig> ports = const {},
  bool ospfEnabled = false,
}) {
  final base = defaultInterfacesFor(type);
  return DeviceNode(
    nodeId: id,
    label: label,
    type: type,
    model: 'Generic',
    position: Position(x: x, y: y),
    interfaces: [
      for (var i = 0; i < base.length; i++)
        if (ports[i] case final configured?)
          configured.copyWith(name: base[i].name)
        else
          base[i],
    ],
    ospfEnabled: ospfEnabled,
  );
}

/// An addressed port, written the way a task brief writes one.
InterfaceConfig _ip(String ip, String mask, {String? gateway, int? vlan}) =>
    InterfaceConfig(name: 'eth0', ip: ip, subnet: mask, gateway: gateway, vlan: vlan);

/// An access port assigned to a VLAN, carrying no address of its own.
InterfaceConfig _vlan(int id) => InterfaceConfig(name: 'eth0', vlan: id);

/// The Free Practice curriculum.
///
/// Levels 1–4 are the original starter set, kept exactly as they were —
/// students partway through them keep their progress and see the same
/// titles. Levels 5–20 extend the progression from there.
///
/// Ordered to follow the sequence a networking course actually teaches in:
/// end-to-end link → star LAN → gateway → segmentation → redundancy and
/// media → VLAN trunking → internet edge and perimeter security → WAN →
/// hierarchical campus design. That mirrors the CCNA blueprint's own
/// progression, where Layer 2 switching (VLANs, trunking, spanning tree)
/// is taught before IP connectivity, static routing and edge/WAN topics.
///
/// ## Two kinds of level
///
/// **1–20 are cabling levels.** Their answer keys carry no configuration, so
/// they are graded on the physical build alone — devices placed and cables
/// drawn, including the medium. Each differs from the last in *topology*.
///
/// **21 and up are configuration levels.** Their answer keys carry addressing,
/// VLANs and ACLs, and `ConfigGrader` grades the student's canvas against
/// them: the subnet plan, the gateways, the VLAN assignment, the firewall
/// rule. They reuse deliberately simple shapes — the difficulty is in the
/// configuration, not in the cabling, which the first twenty already taught.
///
/// What a level grades is decided entirely by what its answer key configures,
/// so adding an addressed level is a matter of writing the addresses here.
///
/// Titles are the bare topic — no "Level N:" prefix. The level number is
/// rendered as its own badge on every card and tile, so putting it in the
/// title too showed the word "Level" twice.
final List<_SeedLevel> _starterLevels = [
  _SeedLevel(
    practiceLevel: 1,
    title: 'Connect Two PCs',
    description:
        'The smallest possible network. Drag two PCs onto the canvas and '
        'join them with a single copper cable, then press Check Connection. '
        'Two directly cabled hosts on the same subnet can talk without any '
        'switch or router at all — but both PCs transmit on the same pins, '
        'so this one link needs a Crossover cable to swap the pairs over. '
        'Straight-through would leave both of them shouting into the '
        "other's mouth.",
    difficulty: DifficultyLevel.beginner,
    nodes: [
      _node('pc1', 'PC1', DeviceType.pc, 140, 200),
      _node('pc2', 'PC2', DeviceType.pc, 460, 200),
    ],
    links: [_link('e1', 'pc1', 'pc2')],
  ),
  _SeedLevel(
    practiceLevel: 2,
    title: 'Build a Star Network',
    description:
        'Direct cabling stops scaling at two hosts. Add a switch and run an '
        'Ethernet cable from each of PC1, PC2 and PC3 to it. This star '
        'topology is how essentially every real LAN is wired: one failed '
        'cable takes down one host, not the whole network.',
    difficulty: DifficultyLevel.beginner,
    nodes: [
      _node('pc1', 'PC1', DeviceType.pc, 140, 120),
      _node('pc2', 'PC2', DeviceType.pc, 140, 320),
      _node('pc3', 'PC3', DeviceType.pc, 140, 520),
      _node('sw1', 'Switch1', DeviceType.switchDevice, 460, 320),
    ],
    links: [
      _link('e1', 'pc1', 'sw1'),
      _link('e2', 'pc2', 'sw1'),
      _link('e3', 'pc3', 'sw1'),
    ],
  ),
  _SeedLevel(
    practiceLevel: 3,
    title: 'Switch to Router',
    description:
        'A switch only moves frames inside one subnet. Cable PC1 and PC2 to '
        'Switch1, then uplink Switch1 to Router1 — the default gateway every '
        'host sends off-subnet traffic to. All three links are '
        'Straight-Through: a router is a host as far as the wiring is '
        'concerned, so it cables into a switch exactly the way a PC does.',
    difficulty: DifficultyLevel.beginner,
    nodes: [
      _node('pc1', 'PC1', DeviceType.pc, 140, 140),
      _node('pc2', 'PC2', DeviceType.pc, 140, 340),
      _node('sw1', 'Switch1', DeviceType.switchDevice, 440, 240),
      _node('r1', 'Router1', DeviceType.router, 740, 240),
    ],
    links: [
      _link('e1', 'pc1', 'sw1'),
      _link('e2', 'pc2', 'sw1'),
      _link('e3', 'sw1', 'r1'),
    ],
  ),
  _SeedLevel(
    practiceLevel: 4,
    title: 'Add a Server',
    description:
        'Put a shared resource on the LAN. Connect PC1, PC2 and Server1 all '
        'to Switch1, and uplink Switch1 to Router1. Traffic between the PCs '
        'and the server stays local to the switch and never touches the '
        'router.',
    difficulty: DifficultyLevel.beginner,
    nodes: [
      _node('pc1', 'PC1', DeviceType.pc, 140, 120),
      _node('pc2', 'PC2', DeviceType.pc, 140, 320),
      _node('srv1', 'Server1', DeviceType.server, 140, 520),
      _node('sw1', 'Switch1', DeviceType.switchDevice, 440, 320),
      _node('r1', 'Router1', DeviceType.router, 740, 320),
    ],
    links: [
      _link('e1', 'pc1', 'sw1'),
      _link('e2', 'pc2', 'sw1'),
      _link('e3', 'srv1', 'sw1'),
      _link('e4', 'sw1', 'r1'),
    ],
  ),
  _SeedLevel(
    practiceLevel: 5,
    title: 'Two LANs, One Router',
    description:
        'Split the network in two. Cable PC1 and PC2 to Switch1, PC3 and PC4 '
        'to Switch2, then connect both switches to Router1. Each switch is '
        'its own broadcast domain and subnet, and Router1 is the only path '
        'between them.',
    difficulty: DifficultyLevel.intermediate,
    nodes: [
      _node('pc1', 'PC1', DeviceType.pc, 140, 100),
      _node('pc2', 'PC2', DeviceType.pc, 140, 280),
      _node('pc3', 'PC3', DeviceType.pc, 140, 480),
      _node('pc4', 'PC4', DeviceType.pc, 140, 660),
      _node('sw1', 'Switch1', DeviceType.switchDevice, 440, 190),
      _node('sw2', 'Switch2', DeviceType.switchDevice, 440, 570),
      _node('r1', 'Router1', DeviceType.router, 760, 380),
    ],
    links: [
      _link('e1', 'pc1', 'sw1'),
      _link('e2', 'pc2', 'sw1'),
      _link('e3', 'pc3', 'sw2'),
      _link('e4', 'pc4', 'sw2'),
      _link('e5', 'sw1', 'r1'),
      _link('e6', 'sw2', 'r1'),
    ],
  ),
  _SeedLevel(
    practiceLevel: 6,
    title: 'Extended Star Uplink',
    description:
        'Grow the LAN by stacking switches instead of buying a bigger one. '
        'Cable PC1 and PC2 to Switch2 (the access switch), uplink Switch2 to '
        'Switch1 (the distribution switch), and uplink Switch1 to Router1. '
        'This extended star is the shape real wiring closets take.',
    difficulty: DifficultyLevel.intermediate,
    nodes: [
      _node('pc1', 'PC1', DeviceType.pc, 140, 160),
      _node('pc2', 'PC2', DeviceType.pc, 140, 380),
      _node('sw1', 'Switch1', DeviceType.switchDevice, 720, 270),
      _node('sw2', 'Switch2', DeviceType.switchDevice, 440, 270),
      _node('r1', 'Router1', DeviceType.router, 1000, 270),
    ],
    links: [
      _link('e1', 'pc1', 'sw2'),
      _link('e2', 'pc2', 'sw2'),
      _link('e3', 'sw2', 'sw1'),
      _link('e4', 'sw1', 'r1'),
    ],
  ),
  _SeedLevel(
    practiceLevel: 7,
    title: 'Daisy-Chain the Wiring Closets',
    description:
        'Three floors, three closets. Cable PC1 to Switch1, then chain '
        'Switch1 to Switch2 and Switch2 to Switch3, and uplink Switch3 to '
        'Router1. A cascade like this is quick to wire but every switch '
        'depends on the one before it — which is what the next redundancy '
        'levels fix.',
    difficulty: DifficultyLevel.intermediate,
    nodes: [
      _node('pc1', 'PC1', DeviceType.pc, 140, 280),
      _node('sw1', 'Switch1', DeviceType.switchDevice, 400, 280),
      _node('sw2', 'Switch2', DeviceType.switchDevice, 640, 280),
      _node('sw3', 'Switch3', DeviceType.switchDevice, 880, 280),
      _node('r1', 'Router1', DeviceType.router, 1120, 280),
    ],
    links: [
      _link('e1', 'pc1', 'sw1'),
      _link('e2', 'sw1', 'sw2'),
      _link('e3', 'sw2', 'sw3'),
      _link('e4', 'sw3', 'r1'),
    ],
  ),
  _SeedLevel(
    practiceLevel: 8,
    title: 'Server Farm',
    description:
        'Consolidate the services. Connect Server1, Server2 and Server3 to '
        'Switch1, add PC1 as the client, then uplink Switch1 to Router1. '
        'Grouping servers behind one switch is what lets them share high-'
        'speed local links and a single security boundary.',
    difficulty: DifficultyLevel.intermediate,
    nodes: [
      _node('pc1', 'PC1', DeviceType.pc, 140, 320),
      _node('srv1', 'Server1', DeviceType.server, 700, 100),
      _node('srv2', 'Server2', DeviceType.server, 700, 300),
      _node('srv3', 'Server3', DeviceType.server, 700, 500),
      _node('sw1', 'Switch1', DeviceType.switchDevice, 420, 320),
      _node('r1', 'Router1', DeviceType.router, 420, 560),
    ],
    links: [
      _link('e1', 'pc1', 'sw1'),
      _link('e2', 'srv1', 'sw1'),
      _link('e3', 'srv2', 'sw1'),
      _link('e4', 'srv3', 'sw1'),
      _link('e5', 'sw1', 'r1'),
    ],
  ),
  _SeedLevel(
    practiceLevel: 9,
    title: 'Redundant Switch Ring',
    description:
        'Build a loop on purpose. Cable Switch1 to Switch2, Switch2 to '
        'Switch3 and Switch3 back to Switch1, then hang PC1 off Switch1 and '
        'PC2 off Switch2. Any one link can now fail without isolating a '
        'switch — and Spanning Tree Protocol is what stops the ring '
        'broadcast-storming itself.',
    difficulty: DifficultyLevel.intermediate,
    nodes: [
      _node('pc1', 'PC1', DeviceType.pc, 140, 140),
      _node('pc2', 'PC2', DeviceType.pc, 140, 500),
      _node('sw1', 'Switch1', DeviceType.switchDevice, 440, 140),
      _node('sw2', 'Switch2', DeviceType.switchDevice, 440, 500),
      _node('sw3', 'Switch3', DeviceType.switchDevice, 760, 320),
    ],
    links: [
      _link('e1', 'pc1', 'sw1'),
      _link('e2', 'pc2', 'sw2'),
      _link('e3', 'sw1', 'sw2'),
      _link('e4', 'sw2', 'sw3'),
      _link('e5', 'sw3', 'sw1'),
    ],
  ),
  _SeedLevel(
    practiceLevel: 10,
    title: 'Dual-Homed Server',
    description:
        'Protect the server, not just the switches. Cable PC1 to Switch1 and '
        'PC2 to Switch2, link Switch1 to Switch2, then connect Server1 to '
        'BOTH switches. With two network cards on two different switches, '
        'the server survives losing either one.',
    difficulty: DifficultyLevel.intermediate,
    nodes: [
      _node('pc1', 'PC1', DeviceType.pc, 140, 140),
      _node('pc2', 'PC2', DeviceType.pc, 140, 480),
      _node('srv1', 'Server1', DeviceType.server, 760, 310),
      _node('sw1', 'Switch1', DeviceType.switchDevice, 440, 140),
      _node('sw2', 'Switch2', DeviceType.switchDevice, 440, 480),
    ],
    links: [
      _link('e1', 'pc1', 'sw1'),
      _link('e2', 'pc2', 'sw2'),
      _link('e3', 'sw1', 'sw2'),
      _link('e4', 'srv1', 'sw1'),
      _link('e5', 'srv1', 'sw2'),
    ],
  ),
  _SeedLevel(
    practiceLevel: 11,
    title: 'Fiber Backbone',
    description:
        'Copper runs out of reach at about 100 metres. Cable PC1 and PC2 to '
        'Switch1 with Ethernet, then link Switch1 to Switch2 with a Fibre '
        'cable — the between-buildings backbone run — and connect Switch2 to '
        'Router1 with Ethernet. Pick the cable medium from the toolbar '
        'before you draw each link.',
    difficulty: DifficultyLevel.intermediate,
    nodes: [
      _node('pc1', 'PC1', DeviceType.pc, 140, 160),
      _node('pc2', 'PC2', DeviceType.pc, 140, 380),
      _node('sw1', 'Switch1', DeviceType.switchDevice, 440, 270),
      _node('sw2', 'Switch2', DeviceType.switchDevice, 760, 270),
      _node('r1', 'Router1', DeviceType.router, 1040, 270),
    ],
    links: [
      _link('e1', 'pc1', 'sw1'),
      _link('e2', 'pc2', 'sw1'),
      _link('e3', 'sw1', 'sw2', cableType: 'Fiber'),
      _link('e4', 'sw2', 'r1'),
    ],
  ),
  _SeedLevel(
    practiceLevel: 12,
    title: 'Router on a Stick',
    description:
        'One router interface, several VLANs. Cable PC1 through PC4 to '
        'Switch1, then run a single Ethernet uplink from Switch1 to Router1. '
        'That one link is the 802.1Q trunk: the router sub-interfaces on it '
        'route between the VLANs the four PCs sit in.',
    difficulty: DifficultyLevel.intermediate,
    nodes: [
      _node('pc1', 'PC1', DeviceType.pc, 140, 100),
      _node('pc2', 'PC2', DeviceType.pc, 140, 280),
      _node('pc3', 'PC3', DeviceType.pc, 140, 460),
      _node('pc4', 'PC4', DeviceType.pc, 140, 640),
      _node('sw1', 'Switch1', DeviceType.switchDevice, 480, 370),
      _node('r1', 'Router1', DeviceType.router, 800, 370),
    ],
    links: [
      _link('e1', 'pc1', 'sw1'),
      _link('e2', 'pc2', 'sw1'),
      _link('e3', 'pc3', 'sw1'),
      _link('e4', 'pc4', 'sw1'),
      _link('e5', 'sw1', 'r1'),
    ],
  ),
  _SeedLevel(
    practiceLevel: 13,
    title: 'Reach the Internet',
    description:
        'Give the LAN a way out. Cable PC1 and PC2 to Switch1, uplink '
        'Switch1 to Router1, then connect Router1 to Cloud1 — the ISP. '
        'Router1 is now the border between your private addresses and the '
        'public internet.',
    difficulty: DifficultyLevel.intermediate,
    nodes: [
      _node('pc1', 'PC1', DeviceType.pc, 140, 160),
      _node('pc2', 'PC2', DeviceType.pc, 140, 380),
      _node('sw1', 'Switch1', DeviceType.switchDevice, 440, 270),
      _node('r1', 'Router1', DeviceType.router, 740, 270),
      _node('cloud1', 'Cloud1', DeviceType.cloud, 1020, 270),
    ],
    links: [
      _link('e1', 'pc1', 'sw1'),
      _link('e2', 'pc2', 'sw1'),
      _link('e3', 'sw1', 'r1'),
      _link('e4', 'r1', 'cloud1'),
    ],
  ),
  _SeedLevel(
    practiceLevel: 14,
    title: 'Firewall at the Edge',
    description:
        'Put a security device in the path. Cable PC1 and PC2 to Switch1, '
        'Switch1 to Firewall1, Firewall1 to Router1 and Router1 to Cloud1. '
        'Every packet leaving the LAN now crosses the firewall, so inbound '
        'traffic can be filtered before it ever reaches a host.',
    difficulty: DifficultyLevel.advanced,
    nodes: [
      _node('pc1', 'PC1', DeviceType.pc, 140, 160),
      _node('pc2', 'PC2', DeviceType.pc, 140, 380),
      _node('sw1', 'Switch1', DeviceType.switchDevice, 420, 270),
      _node('fw1', 'Firewall1', DeviceType.firewall, 700, 270),
      _node('r1', 'Router1', DeviceType.router, 980, 270),
      _node('cloud1', 'Cloud1', DeviceType.cloud, 1240, 270),
    ],
    links: [
      _link('e1', 'pc1', 'sw1'),
      _link('e2', 'pc2', 'sw1'),
      _link('e3', 'sw1', 'fw1'),
      _link('e4', 'fw1', 'r1'),
      _link('e5', 'r1', 'cloud1'),
    ],
  ),
  _SeedLevel(
    practiceLevel: 15,
    title: 'Build a DMZ',
    description:
        'Public servers do not belong on the internal LAN. Cable PC1 and PC2 '
        'to Switch1 and Switch1 to Firewall1, then hang Server1 off '
        'Firewall1 on its own leg — the DMZ. Finish with Firewall1 to '
        'Router1 and Router1 to Cloud1. A compromised public server now has '
        'no direct path to the internal PCs.',
    difficulty: DifficultyLevel.advanced,
    nodes: [
      _node('pc1', 'PC1', DeviceType.pc, 140, 160),
      _node('pc2', 'PC2', DeviceType.pc, 140, 380),
      _node('srv1', 'Server1', DeviceType.server, 700, 560),
      _node('sw1', 'Switch1', DeviceType.switchDevice, 420, 270),
      _node('fw1', 'Firewall1', DeviceType.firewall, 700, 270),
      _node('r1', 'Router1', DeviceType.router, 980, 270),
      _node('cloud1', 'Cloud1', DeviceType.cloud, 1240, 270),
    ],
    links: [
      _link('e1', 'pc1', 'sw1'),
      _link('e2', 'pc2', 'sw1'),
      _link('e3', 'sw1', 'fw1'),
      _link('e4', 'fw1', 'srv1'),
      _link('e5', 'fw1', 'r1'),
      _link('e6', 'r1', 'cloud1'),
    ],
  ),
  _SeedLevel(
    practiceLevel: 16,
    title: 'Branch Office WAN Link',
    description:
        'Join two sites. Build the head office as PC1 to Switch1 to Router1, '
        'the branch as PC2 to Switch2 to Router2, then join Router1 to '
        'Router2 with a Serial cable — the leased WAN line. Serial is a '
        'different medium from Ethernet, so switch cable type in the toolbar '
        'before drawing that link.',
    difficulty: DifficultyLevel.advanced,
    nodes: [
      _node('pc1', 'PC1', DeviceType.pc, 140, 160),
      _node('pc2', 'PC2', DeviceType.pc, 140, 500),
      _node('sw1', 'Switch1', DeviceType.switchDevice, 420, 160),
      _node('sw2', 'Switch2', DeviceType.switchDevice, 420, 500),
      _node('r1', 'Router1', DeviceType.router, 720, 160),
      _node('r2', 'Router2', DeviceType.router, 720, 500),
    ],
    links: [
      _link('e1', 'pc1', 'sw1'),
      _link('e2', 'sw1', 'r1'),
      _link('e3', 'pc2', 'sw2'),
      _link('e4', 'sw2', 'r2'),
      _link('e5', 'r1', 'r2', cableType: 'Serial'),
    ],
  ),
  _SeedLevel(
    practiceLevel: 17,
    title: 'Hub-and-Spoke WAN',
    description:
        'One head office, two branches. Build the hub as PC1 to Switch1 to '
        'Router1, then give Router2 and Router3 a PC each through Switch2 '
        'and Switch3. Join both spokes back to Router1 with Serial cables. '
        'Branch-to-branch traffic has to transit the hub — that is the '
        'trade-off this design makes.',
    difficulty: DifficultyLevel.advanced,
    nodes: [
      _node('pc1', 'PC1', DeviceType.pc, 140, 320),
      _node('pc2', 'PC2', DeviceType.pc, 1120, 120),
      _node('pc3', 'PC3', DeviceType.pc, 1120, 520),
      _node('sw1', 'Switch1', DeviceType.switchDevice, 400, 320),
      _node('sw2', 'Switch2', DeviceType.switchDevice, 900, 120),
      _node('sw3', 'Switch3', DeviceType.switchDevice, 900, 520),
      _node('r1', 'Router1', DeviceType.router, 640, 320),
      _node('r2', 'Router2', DeviceType.router, 680, 120),
      _node('r3', 'Router3', DeviceType.router, 680, 520),
    ],
    links: [
      _link('e1', 'pc1', 'sw1'),
      _link('e2', 'sw1', 'r1'),
      _link('e3', 'pc2', 'sw2'),
      _link('e4', 'sw2', 'r2'),
      _link('e5', 'pc3', 'sw3'),
      _link('e6', 'sw3', 'r3'),
      _link('e7', 'r1', 'r2', cableType: 'Serial'),
      _link('e8', 'r1', 'r3', cableType: 'Serial'),
    ],
  ),
  _SeedLevel(
    practiceLevel: 18,
    title: 'Redundant Gateways',
    description:
        'One router is a single point of failure. Cable PC1 and PC2 to '
        'Switch1, then uplink Switch1 to both Router1 and Router2, and '
        'connect each router to Cloud1. First-hop redundancy protocols like '
        'HSRP let the two routers share one virtual gateway address, so if '
        'one dies the hosts never notice.',
    difficulty: DifficultyLevel.advanced,
    nodes: [
      _node('pc1', 'PC1', DeviceType.pc, 140, 200),
      _node('pc2', 'PC2', DeviceType.pc, 140, 440),
      _node('sw1', 'Switch1', DeviceType.switchDevice, 440, 320),
      _node('r1', 'Router1', DeviceType.router, 760, 160),
      _node('r2', 'Router2', DeviceType.router, 760, 480),
      _node('cloud1', 'Cloud1', DeviceType.cloud, 1060, 320),
    ],
    links: [
      _link('e1', 'pc1', 'sw1'),
      _link('e2', 'pc2', 'sw1'),
      _link('e3', 'sw1', 'r1'),
      _link('e4', 'sw1', 'r2'),
      _link('e5', 'r1', 'cloud1'),
      _link('e6', 'r2', 'cloud1'),
    ],
  ),
  _SeedLevel(
    practiceLevel: 19,
    title: 'Three-Tier Campus',
    description:
        'The standard enterprise design. Access layer: PC1 and PC2 to '
        'Switch1, PC3 and PC4 to Switch2. Distribution/core: link both '
        'access switches up to Switch3 with Fibre. Then Switch3 to Router1 '
        'and Router1 to Cloud1. Access, distribution and core each have one '
        'clear job.',
    difficulty: DifficultyLevel.advanced,
    nodes: [
      _node('pc1', 'PC1', DeviceType.pc, 140, 100),
      _node('pc2', 'PC2', DeviceType.pc, 140, 280),
      _node('pc3', 'PC3', DeviceType.pc, 140, 480),
      _node('pc4', 'PC4', DeviceType.pc, 140, 660),
      _node('sw1', 'Switch1', DeviceType.switchDevice, 440, 190),
      _node('sw2', 'Switch2', DeviceType.switchDevice, 440, 570),
      _node('sw3', 'Switch3', DeviceType.switchDevice, 740, 380),
      _node('r1', 'Router1', DeviceType.router, 1020, 380),
      _node('cloud1', 'Cloud1', DeviceType.cloud, 1280, 380),
    ],
    links: [
      _link('e1', 'pc1', 'sw1'),
      _link('e2', 'pc2', 'sw1'),
      _link('e3', 'pc3', 'sw2'),
      _link('e4', 'pc4', 'sw2'),
      _link('e5', 'sw1', 'sw3', cableType: 'Fiber'),
      _link('e6', 'sw2', 'sw3', cableType: 'Fiber'),
      _link('e7', 'sw3', 'r1'),
      _link('e8', 'r1', 'cloud1'),
    ],
  ),
  _SeedLevel(
    practiceLevel: 20,
    title: 'Enterprise Network Capstone',
    description:
        'Everything at once. Access: PC1 and PC2 to Switch1, PC3 to '
        'Switch2. Core: both access switches to Switch3 over Fibre. '
        'Perimeter: Switch3 to Firewall1, Server1 off Firewall1 as the DMZ, '
        'Firewall1 to Router1, and Router1 to Cloud1. Get the media right — '
        'the two core uplinks are Fibre, everything else Ethernet.',
    difficulty: DifficultyLevel.advanced,
    nodes: [
      _node('pc1', 'PC1', DeviceType.pc, 140, 120),
      _node('pc2', 'PC2', DeviceType.pc, 140, 300),
      _node('pc3', 'PC3', DeviceType.pc, 140, 520),
      _node('srv1', 'Server1', DeviceType.server, 1020, 620),
      _node('sw1', 'Switch1', DeviceType.switchDevice, 440, 210),
      _node('sw2', 'Switch2', DeviceType.switchDevice, 440, 520),
      _node('sw3', 'Switch3', DeviceType.switchDevice, 740, 360),
      _node('fw1', 'Firewall1', DeviceType.firewall, 1020, 360),
      _node('r1', 'Router1', DeviceType.router, 1300, 360),
      _node('cloud1', 'Cloud1', DeviceType.cloud, 1560, 360),
    ],
    links: [
      _link('e1', 'pc1', 'sw1'),
      _link('e2', 'pc2', 'sw1'),
      _link('e3', 'pc3', 'sw2'),
      _link('e4', 'sw1', 'sw3', cableType: 'Fiber'),
      _link('e5', 'sw2', 'sw3', cableType: 'Fiber'),
      _link('e6', 'sw3', 'fw1'),
      _link('e7', 'fw1', 'srv1'),
      _link('e8', 'fw1', 'r1'),
      _link('e9', 'r1', 'cloud1'),
    ],
  ),
  // ---------------------------------------------------------------------
  // Configuration levels. Shapes stay simple on purpose: what is being
  // graded from here on is what the student types into the property
  // inspector, not how many boxes they can wire together.
  // ---------------------------------------------------------------------
  _SeedLevel(
    practiceLevel: 21,
    title: 'Address the Star',
    description:
        'Cabling alone does not make a network. Wire PC1, PC2 and PC3 to '
        'Switch1, then give each one an address in 192.168.10.0/24 with the '
        'mask 255.255.255.0. Any host address in that range will do — .11, '
        '.12 and .13 are the conventional choice — but .0 is the network '
        'itself and .255 is the broadcast address, so neither can belong to '
        'a host.',
    difficulty: DifficultyLevel.beginner,
    nodes: [
      _cfgNode(
        'pc1',
        'PC1',
        DeviceType.pc,
        140,
        120,
        ports: {0: _ip('192.168.10.11', '255.255.255.0')},
      ),
      _cfgNode(
        'pc2',
        'PC2',
        DeviceType.pc,
        140,
        320,
        ports: {0: _ip('192.168.10.12', '255.255.255.0')},
      ),
      _cfgNode(
        'pc3',
        'PC3',
        DeviceType.pc,
        140,
        520,
        ports: {0: _ip('192.168.10.13', '255.255.255.0')},
      ),
      _node('sw1', 'Switch1', DeviceType.switchDevice, 460, 320),
    ],
    links: [
      _link('e1', 'pc1', 'sw1'),
      _link('e2', 'pc2', 'sw1'),
      _link('e3', 'pc3', 'sw1'),
    ],
  ),
  _SeedLevel(
    practiceLevel: 22,
    title: 'Give the LAN a Gateway',
    description:
        'A host can only talk inside its own subnet unless it knows where to '
        'send everything else. Build PC1 and PC2 into Switch1 and uplink it '
        'to Router1. Address the LAN 192.168.20.0/24, put the router on '
        '192.168.20.1, and set that same address as the default gateway on '
        'both PCs. A gateway outside the host subnet is unreachable, which '
        'is the most common way this is got wrong.',
    difficulty: DifficultyLevel.beginner,
    nodes: [
      _cfgNode(
        'pc1',
        'PC1',
        DeviceType.pc,
        140,
        140,
        ports: {
          0: _ip('192.168.20.11', '255.255.255.0', gateway: '192.168.20.1'),
        },
      ),
      _cfgNode(
        'pc2',
        'PC2',
        DeviceType.pc,
        140,
        340,
        ports: {
          0: _ip('192.168.20.12', '255.255.255.0', gateway: '192.168.20.1'),
        },
      ),
      _node('sw1', 'Switch1', DeviceType.switchDevice, 440, 240),
      _cfgNode(
        'r1',
        'Router1',
        DeviceType.router,
        740,
        240,
        ports: {0: _ip('192.168.20.1', '255.255.255.0')},
      ),
    ],
    links: [
      _link('e1', 'pc1', 'sw1'),
      _link('e2', 'pc2', 'sw1'),
      _link('e3', 'sw1', 'r1'),
    ],
  ),
  _SeedLevel(
    practiceLevel: 23,
    title: 'Two Subnets, One Router',
    description:
        'Each router interface is the boundary of its own subnet. Build two '
        'LANs — PC1 on Switch1, PC2 on Switch2 — and uplink both switches to '
        'Router1. Address the first 10.10.1.0/24 and the second '
        '10.10.2.0/24, giving each router interface the .1 of its own side '
        'and pointing each PC at the router on its own side. Address them '
        'both in one subnet and the router has nothing to route between.',
    difficulty: DifficultyLevel.intermediate,
    nodes: [
      _cfgNode(
        'pc1',
        'PC1',
        DeviceType.pc,
        140,
        140,
        ports: {0: _ip('10.10.1.11', '255.255.255.0', gateway: '10.10.1.1')},
      ),
      _cfgNode(
        'pc2',
        'PC2',
        DeviceType.pc,
        140,
        480,
        ports: {0: _ip('10.10.2.11', '255.255.255.0', gateway: '10.10.2.1')},
      ),
      _node('sw1', 'Switch1', DeviceType.switchDevice, 440, 140),
      _node('sw2', 'Switch2', DeviceType.switchDevice, 440, 480),
      _cfgNode(
        'r1',
        'Router1',
        DeviceType.router,
        760,
        310,
        ports: {
          0: _ip('10.10.1.1', '255.255.255.0'),
          1: _ip('10.10.2.1', '255.255.255.0'),
        },
      ),
    ],
    links: [
      _link('e1', 'pc1', 'sw1'),
      _link('e2', 'sw1', 'r1'),
      _link('e3', 'pc2', 'sw2'),
      _link('e4', 'sw2', 'r1'),
    ],
  ),
  _SeedLevel(
    practiceLevel: 24,
    title: 'Split a /24 in Half',
    description:
        'Subnetting is borrowing a bit from the host part. Take '
        '192.168.50.0/24 and split it into two /25 networks — '
        '192.168.50.0/25 and 192.168.50.128/25, mask 255.255.255.128 — one '
        'per side of Router1. Give each router interface the first usable '
        'address of its half (.1 and .129), and put a PC in each. Half of a '
        '/24 has 126 usable addresses, and .127 is now a broadcast address, '
        'not a host.',
    difficulty: DifficultyLevel.intermediate,
    nodes: [
      _cfgNode(
        'pc1',
        'PC1',
        DeviceType.pc,
        140,
        140,
        ports: {
          0: _ip('192.168.50.10', '255.255.255.128', gateway: '192.168.50.1'),
        },
      ),
      _cfgNode(
        'pc2',
        'PC2',
        DeviceType.pc,
        140,
        480,
        ports: {
          0: _ip(
            '192.168.50.140',
            '255.255.255.128',
            gateway: '192.168.50.129',
          ),
        },
      ),
      _node('sw1', 'Switch1', DeviceType.switchDevice, 440, 140),
      _node('sw2', 'Switch2', DeviceType.switchDevice, 440, 480),
      _cfgNode(
        'r1',
        'Router1',
        DeviceType.router,
        760,
        310,
        ports: {
          0: _ip('192.168.50.1', '255.255.255.128'),
          1: _ip('192.168.50.129', '255.255.255.128'),
        },
      ),
    ],
    links: [
      _link('e1', 'pc1', 'sw1'),
      _link('e2', 'sw1', 'r1'),
      _link('e3', 'pc2', 'sw2'),
      _link('e4', 'sw2', 'r1'),
    ],
  ),
  _SeedLevel(
    practiceLevel: 25,
    title: 'Separate Departments with VLANs',
    description:
        'One switch can hold two networks that cannot hear each other. Wire '
        'four PCs into Switch1, then put its first two ports in VLAN 10 and '
        'its last two in VLAN 20. Address the VLAN 10 pair in '
        '192.168.30.0/24 and the VLAN 20 pair in 192.168.40.0/24. The VLAN '
        'is what makes those two subnets legitimate on one switch — without '
        'it, four hosts on one box in two subnets simply cannot reach each '
        'other.',
    difficulty: DifficultyLevel.intermediate,
    nodes: [
      _cfgNode(
        'pc1',
        'PC1',
        DeviceType.pc,
        140,
        100,
        ports: {0: _ip('192.168.30.11', '255.255.255.0')},
      ),
      _cfgNode(
        'pc2',
        'PC2',
        DeviceType.pc,
        140,
        280,
        ports: {0: _ip('192.168.30.12', '255.255.255.0')},
      ),
      _cfgNode(
        'pc3',
        'PC3',
        DeviceType.pc,
        140,
        480,
        ports: {0: _ip('192.168.40.11', '255.255.255.0')},
      ),
      _cfgNode(
        'pc4',
        'PC4',
        DeviceType.pc,
        140,
        660,
        ports: {0: _ip('192.168.40.12', '255.255.255.0')},
      ),
      _cfgNode(
        'sw1',
        'Switch1',
        DeviceType.switchDevice,
        480,
        380,
        ports: {
          0: _vlan(10),
          1: _vlan(10),
          2: _vlan(20),
          3: _vlan(20),
        },
      ),
    ],
    links: [
      _link('e1', 'pc1', 'sw1'),
      _link('e2', 'pc2', 'sw1'),
      _link('e3', 'pc3', 'sw1'),
      _link('e4', 'pc4', 'sw1'),
    ],
  ),
  _SeedLevel(
    practiceLevel: 26,
    title: 'Block Ping at the Firewall',
    description:
        'A firewall is a router that says no. Put Firewall1 between PC1 and '
        'Server1: address the inside 172.16.1.0/24 and the server side '
        '172.16.2.0/24, with the firewall holding .1 on each and each host '
        'pointing at it as their gateway. Then add the rule that does the '
        'work — deny icmp from any to 172.16.2.10 — so the server stops '
        'answering pings while everything else still reaches it.',
    difficulty: DifficultyLevel.advanced,
    nodes: [
      _cfgNode(
        'pc1',
        'PC1',
        DeviceType.pc,
        140,
        300,
        ports: {
          0: _ip('172.16.1.10', '255.255.255.0', gateway: '172.16.1.1'),
        },
      ),
      _cfgNode(
        'fw1',
        'Firewall1',
        DeviceType.firewall,
        460,
        300,
        ports: {
          0: _ip('172.16.1.1', '255.255.255.0'),
          1: InterfaceConfig(
            name: 'eth1',
            ip: '172.16.2.1',
            subnet: '255.255.255.0',
            acls: const [
              AclRule(
                action: 'deny',
                protocol: 'icmp',
                src: 'any',
                dst: '172.16.2.10',
              ),
            ],
          ),
        },
      ),
      _cfgNode(
        'srv1',
        'Server1',
        DeviceType.server,
        800,
        300,
        ports: {
          0: _ip('172.16.2.10', '255.255.255.0', gateway: '172.16.2.1'),
        },
      ),
    ],
    links: [
      _link('e1', 'pc1', 'fw1'),
      _link('e2', 'fw1', 'srv1'),
    ],
  ),
  // ---------------------------------------------------------------------
  // Desk Setup. Level ids continue from the networking set rather than
  // renumbering it: students hold progress against levels 1-26, and the
  // curriculum's *order* is defined by PracticeStage, not by these numbers.
  // ---------------------------------------------------------------------
  _SeedLevel(
    practiceLevel: 27,
    title: 'Power On',
    description:
        'Start where every setup starts: a tower and a screen. Drag the '
        'System Unit and the Monitor onto the canvas and run a video cable '
        'between them. The tower has two video sockets — HDMI and the older '
        'VGA — and the monitor takes either, so long as both ends of your '
        'cable are the same shape.',
    difficulty: DifficultyLevel.beginner,
    nodes: [
      _node('pc', 'Tower1', DeviceType.systemUnit, 220, 260),
      _node('mon', 'Monitor1', DeviceType.monitor, 560, 260),
    ],
    links: [_plug('e1', 'pc', 'hdmi1', 'mon', 'hdmi1')],
  ),
  _SeedLevel(
    practiceLevel: 28,
    title: 'Point and Click',
    description:
        'A screen you cannot click on is a photograph. Add the Mouse and '
        'plug it into the tower. It ends in a USB plug, and the tower has '
        'four USB sockets — any of them will do. The round PS/2 socket next '
        'to them will not: a USB plug does not fit it.',
    difficulty: DifficultyLevel.beginner,
    nodes: [
      _node('pc', 'Tower1', DeviceType.systemUnit, 220, 240),
      _node('mon', 'Monitor1', DeviceType.monitor, 560, 140),
      _node('mouse', 'Mouse1', DeviceType.mouse, 560, 420),
    ],
    links: [
      _plug('e1', 'pc', 'hdmi1', 'mon', 'hdmi1'),
      _plug('e2', 'pc', 'usb1', 'mouse', 'usb1'),
    ],
  ),
  _SeedLevel(
    practiceLevel: 29,
    title: 'Something to Type On',
    description:
        'Add the Keyboard. This one is an older PS/2 model, so it does not '
        'go in a USB socket — it needs the purple PS/2 keyboard socket. The '
        'green one beside it is for a PS/2 mouse, and a keyboard put there '
        'will not type a thing.',
    difficulty: DifficultyLevel.beginner,
    nodes: [
      _node('pc', 'Tower1', DeviceType.systemUnit, 220, 260),
      _node('mon', 'Monitor1', DeviceType.monitor, 560, 100),
      _node('mouse', 'Mouse1', DeviceType.mouse, 560, 300),
      _node('kb', 'Keyboard1', DeviceType.keyboard, 560, 480),
    ],
    links: [
      _plug('e1', 'pc', 'hdmi1', 'mon', 'hdmi1'),
      _plug('e2', 'pc', 'usb1', 'mouse', 'usb1'),
      _plug('e3', 'pc', 'ps2-kbd', 'kb', 'ps2-kbd'),
    ],
  ),
  _SeedLevel(
    practiceLevel: 30,
    title: 'Paper In, Paper Out',
    description:
        'Build the full workstation: monitor, mouse and keyboard as before, '
        'then add the Printer and the Scanner. Both are USB devices, and the '
        'tower has four USB sockets — enough for all three USB peripherals '
        'with one to spare.',
    difficulty: DifficultyLevel.beginner,
    nodes: [
      _node('pc', 'Tower1', DeviceType.systemUnit, 220, 320),
      _node('mon', 'Monitor1', DeviceType.monitor, 560, 80),
      _node('mouse', 'Mouse1', DeviceType.mouse, 560, 260),
      _node('kb', 'Keyboard1', DeviceType.keyboard, 560, 420),
      _node('prn', 'Printer1', DeviceType.printer, 560, 580),
      _node('scn', 'Scanner1', DeviceType.scanner, 220, 580),
    ],
    links: [
      _plug('e1', 'pc', 'hdmi1', 'mon', 'hdmi1'),
      _plug('e2', 'pc', 'usb1', 'mouse', 'usb1'),
      _plug('e3', 'pc', 'ps2-kbd', 'kb', 'ps2-kbd'),
      _plug('e4', 'pc', 'usb2', 'prn', 'usb1'),
      _plug('e5', 'pc', 'usb3', 'scn', 'usb1'),
    ],
  ),
  _SeedLevel(
    practiceLevel: 31,
    title: 'On the Network',
    description:
        'One socket on the tower is not for a peripheral at all. Build the '
        'workstation, then run an Ethernet cable from the tower to Switch1 — '
        'the same straight-through cable a PC uses anywhere else. That is the '
        'port the rest of this curriculum runs through.',
    difficulty: DifficultyLevel.beginner,
    nodes: [
      _node('pc', 'Tower1', DeviceType.systemUnit, 220, 300),
      _node('mon', 'Monitor1', DeviceType.monitor, 540, 90),
      _node('mouse', 'Mouse1', DeviceType.mouse, 540, 270),
      _node('kb', 'Keyboard1', DeviceType.keyboard, 540, 430),
      _node('sw1', 'Switch1', DeviceType.switchDevice, 220, 600),
    ],
    links: [
      _plug('e1', 'pc', 'hdmi1', 'mon', 'hdmi1'),
      _plug('e2', 'pc', 'usb1', 'mouse', 'usb1'),
      _plug('e3', 'pc', 'ps2-kbd', 'kb', 'ps2-kbd'),
      _Link('e4', 'pc', 'sw1', fromPort: 'eth0'),
    ],
  ),
];
