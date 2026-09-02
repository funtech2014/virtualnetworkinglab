/// Input Validation Utility for VirtuaNetLab
///
/// Enforces RegEx validation rules for institutional Matriculation Numbers,
/// Email Addresses, and Password Strength.
class Validators {
  Validators._();

  /// RegEx pattern for institutional Matriculation Numbers
  /// Format: department/school prefix + 4-digit admission year + sequence.
  /// The prefix is any 2–5 letters, not just `NT` — different departments
  /// issue their own codes (NT20240111512, CS20190304232, ENG20220100123),
  /// and hard-coding a single prefix locked every other department out.
  static final RegExp _matricRegExp = RegExp(
    r'^[A-Z]{2,5}\d{4}\d{4,8}$',
    caseSensitive: false,
  );

  /// Looser shape used only to tell a matric number apart from an email at
  /// login: letters followed by digits. A near-miss still routes to the
  /// matric branch so the user gets a format error instead of "invalid email".
  static final RegExp _matricLikeRegExp = RegExp(
    r'^[A-Z]{2,5}\d+$',
    caseSensitive: false,
  );

  /// Standard Email RegEx pattern
  static final RegExp _emailRegExp = RegExp(
    r'^[a-zA-Z0-9.]+@[a-zA-Z0-9]+\.[a-zA-Z]+',
  );

  /// Validates institutional Matriculation Number (e.g., NT20240111512, CS20190304232)
  static bool isValidMatricNumber(String input) {
    final cleanInput = input.trim().toUpperCase();
    return _matricRegExp.hasMatch(cleanInput);
  }

  /// Validates Email Address format
  static bool isValidEmail(String input) {
    final cleanInput = input.trim();
    return _emailRegExp.hasMatch(cleanInput);
  }

  /// Determines whether the login input is a Matriculation Number or Email Address
  static bool isMatricNumber(String input) {
    final cleanInput = input.trim().toUpperCase();
    if (cleanInput.contains('@')) return false;
    return _matricLikeRegExp.hasMatch(cleanInput) ||
        isValidMatricNumber(cleanInput);
  }

  /// Validates password strength (Minimum 6 characters)
  static bool isPasswordValid(String input) {
    return input.length >= 6;
  }

  /// Validates display name non-empty
  static bool isValidDisplayName(String input) {
    return input.trim().isNotEmpty && input.trim().length >= 2;
  }
}
