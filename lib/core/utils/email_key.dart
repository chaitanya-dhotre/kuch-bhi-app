/// Email D-11, the same fold as the server's `email_fold.pb.js`: Gmail and
/// Googlemail drop dots and `+tag` and become gmail.com; every other domain
/// is lowercased only.
String emailKey(String email) {
  final e = email.trim().toLowerCase();
  final at = e.lastIndexOf('@');
  if (at < 0) return e;
  var local = e.substring(0, at);
  final domain = e.substring(at + 1);
  if (domain != 'gmail.com' && domain != 'googlemail.com') return e;
  final plus = local.indexOf('+');
  if (plus >= 0) local = local.substring(0, plus);
  return '${local.replaceAll('.', '')}@gmail.com';
}
