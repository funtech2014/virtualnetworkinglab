import 'package:flutter/material.dart';
import '../../../app/theme/app_theme.dart';
import '../../../core/enums/app_enums.dart';
import 'device_graphic.dart';

/// Which set of hardware a level works with.
///
/// A Desk Setup level has no use for a firewall, and a routing level has no
/// use for a scanner — showing all twelve devices on every level would bury
/// the ones the task actually calls for.
enum DeviceCatalog { network, desk }

/// Sidebar Device Palette Widget for drag-and-drop or tap placement on canvas
class DevicePalette extends StatelessWidget {
  final Function(DeviceType type, String defaultModel) onDeviceSelected;

  /// Defaults to the network devices, which is what every level outside the
  /// Desk Setup stage builds with.
  final DeviceCatalog catalog;

  const DevicePalette({
    super.key,
    required this.onDeviceSelected,
    this.catalog = DeviceCatalog.network,
  });

  @override
  Widget build(BuildContext context) {
    return Container(
      width: 220,
      decoration: BoxDecoration(
        color: AppTheme.surfaceGlass,
        border: const Border(right: BorderSide(color: AppTheme.borderSubtle)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Container(
            padding: const EdgeInsets.all(16),
            decoration: const BoxDecoration(
              border: Border(bottom: BorderSide(color: AppTheme.borderSubtle)),
            ),
            child: Row(
              children: [
                Icon(
                  Icons.developer_board,
                  color: AppTheme.primaryCyan,
                  size: 20,
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    catalog == DeviceCatalog.desk
                        ? 'Desk Hardware'
                        : 'Hardware Library',
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      color: AppTheme.textBright,
                      fontWeight: FontWeight.bold,
                      fontSize: 14,
                    ),
                  ),
                ),
              ],
            ),
          ),
          Expanded(
            child: ListView(
              padding: const EdgeInsets.all(12),
              children: catalog == DeviceCatalog.desk
                  ? _deskTiles()
                  : _networkTiles(),
            ),
          ),
        ],
      ),
    );
  }

  /// The desk hardware a workstation is built from. The tower comes first
  /// because everything else plugs into it; the switch is on the end for the
  /// level that puts the finished workstation on a network.
  List<Widget> _deskTiles() => [
    _buildDeviceTile(
      type: DeviceType.systemUnit,
      label: 'System Unit',
      model: 'Tower PC',
      color: AppTheme.primaryBlue,
    ),
    _buildDeviceTile(
      type: DeviceType.monitor,
      label: 'Monitor',
      model: 'HDMI / VGA display',
      color: AppTheme.accentEmerald,
    ),
    _buildDeviceTile(
      type: DeviceType.keyboard,
      label: 'Keyboard',
      model: 'PS/2',
      color: Colors.purpleAccent,
    ),
    _buildDeviceTile(
      type: DeviceType.mouse,
      label: 'Mouse',
      model: 'USB',
      color: AppTheme.primaryCyan,
    ),
    _buildDeviceTile(
      type: DeviceType.printer,
      label: 'Printer',
      model: 'USB',
      color: Colors.orangeAccent,
    ),
    _buildDeviceTile(
      type: DeviceType.scanner,
      label: 'Scanner',
      model: 'USB flatbed',
      color: Colors.tealAccent,
    ),
    _buildDeviceTile(
      type: DeviceType.switchDevice,
      label: 'Switch',
      model: 'Catalyst 2960',
      color: AppTheme.primaryBlue,
    ),
  ];

  List<Widget> _networkTiles() => [
                _buildDeviceTile(
                  type: DeviceType.router,
                  label: 'Router',
                  model: 'Cisco 2911 ISR',
                  color: AppTheme.primaryCyan,
                ),
                _buildDeviceTile(
                  type: DeviceType.switchDevice,
                  label: 'Switch',
                  model: 'Catalyst 2960',
                  color: AppTheme.primaryBlue,
                ),
                _buildDeviceTile(
                  type: DeviceType.firewall,
                  label: 'Firewall',
                  model: 'ASA 5506-X',
                  color: AppTheme.accentCrimson,
                ),
                _buildDeviceTile(
                  type: DeviceType.pc,
                  label: 'Workstation PC',
                  model: 'Ubuntu Host',
                  color: AppTheme.accentEmerald,
                ),
                _buildDeviceTile(
                  type: DeviceType.server,
                  label: 'Server Host',
                  model: 'Enterprise Server',
                  color: Colors.purpleAccent,
                ),
                _buildDeviceTile(
                  type: DeviceType.cloud,
                  label: 'Cloud / WAN',
                  model: 'Internet Gateway',
                  color: Colors.amber,
                ),
  ];

  Widget _buildDeviceTile({
    required DeviceType type,
    required String label,
    required String model,
    required Color color,
  }) {
    return Container(
      margin: const EdgeInsets.only(bottom: 10),
      child: Material(
        color: Colors.transparent,
        child: InkWell(
          onTap: () => onDeviceSelected(type, model),
          borderRadius: BorderRadius.circular(8),
          child: Container(
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(
              color: AppTheme.backgroundMidnight.withValues(alpha: 0.5),
              borderRadius: BorderRadius.circular(8),
              border: Border.all(color: AppTheme.borderSubtle),
            ),
            child: Row(
              children: [
                Container(
                  padding: const EdgeInsets.all(6),
                  decoration: BoxDecoration(
                    color: color.withValues(alpha: 0.15),
                    borderRadius: BorderRadius.circular(6),
                  ),
                  child: DeviceGraphic(type: type, size: 34, accent: color),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        label,
                        style: const TextStyle(
                          color: AppTheme.textBright,
                          fontWeight: FontWeight.w600,
                          fontSize: 13,
                        ),
                      ),
                      Text(
                        model,
                        style: const TextStyle(
                          color: AppTheme.textMuted,
                          fontSize: 11,
                        ),
                      ),
                    ],
                  ),
                ),
                Icon(
                  Icons.add_circle_outline,
                  color: color.withValues(alpha: 0.7),
                  size: 18,
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
