import 'package:flutter/widgets.dart';

/// Every icon in the app, by what it means (round 2, C23). Made by
/// `tool/icon_font/build.py`: change the list there, not this file.
///
/// `…On` is the filled version of the same drawing, for the "on" state.
abstract final class AppIcons {
  static const _family = 'KuchBhiIcons';

  /// Back.
  static const back = IconData(0xe000, fontFamily: _family, matchTextDirection: true);

  /// Close, cancel, clear.
  static const close = IconData(0xe001, fontFamily: _family);

  /// More actions.
  static const more = IconData(0xe002, fontFamily: _family);

  /// Search.
  static const search = IconData(0xe003, fontFamily: _family);

  /// Settings.
  static const settings = IconData(0xe004, fontFamily: _family);

  /// Add or start something new.
  static const add = IconData(0xe005, fontFamily: _family);

  /// The row opens a page.
  static const chevronRight = IconData(0xe006, fontFamily: _family, matchTextDirection: true);

  /// Previous, or slide up.
  static const chevronUp = IconData(0xe007, fontFamily: _family);

  /// Next, or down to the newest.
  static const chevronDown = IconData(0xe008, fontFamily: _family);

  /// Opens outside the app.
  static const openOutside = IconData(0xe009, fontFamily: _family, matchTextDirection: true);

  /// A web link.
  static const link = IconData(0xe00a, fontFamily: _family);

  /// Information.
  static const info = IconData(0xe00b, fontFamily: _family);

  /// Something is wrong here.
  static const error = IconData(0xe00c, fontFamily: _family);

  /// Careful, or not sent.
  static const warning = IconData(0xe00d, fontFamily: _family);

  /// Done, chosen; one tick: sent.
  static const check = IconData(0xe00e, fontFamily: _family);

  /// Finished.
  static const checkCircle = IconData(0xe00f, fontFamily: _family);

  /// Picked, or a rule that is met.
  static const checkCircleOn = IconData(0xe010, fontFamily: _family);

  /// Not picked, or a rule not met yet.
  static const circle = IconData(0xe011, fontFamily: _family);

  /// Pick several.
  static const select = IconData(0xe012, fontFamily: _family);

  /// Try again.
  static const retry = IconData(0xe013, fontFamily: _family);

  /// Play again from the start.
  static const replay = IconData(0xe014, fontFamily: _family);

  /// A message waiting to be sent. Nothing else uses a clock.
  static const waiting = IconData(0xe015, fontFamily: _family);

  /// Two ticks: delivered, or read when blue.
  static const delivered = IconData(0xe016, fontFamily: _family);

  /// Disappearing messages (our own drawing).
  static const disappearing = IconData(0xe017, fontFamily: _family);

  /// Reply.
  static const reply = IconData(0xe018, fontFamily: _family, matchTextDirection: true);

  /// Forward.
  static const forward = IconData(0xe019, fontFamily: _family, matchTextDirection: true);

  /// Copy.
  static const copy = IconData(0xe01a, fontFamily: _family);

  /// Delete.
  static const delete = IconData(0xe01b, fontFamily: _family);

  /// A message that was deleted.
  static const deleted = IconData(0xe01c, fontFamily: _family);

  /// Cancel sending.
  static const cancelSending = IconData(0xe01d, fontFamily: _family);

  /// Edit, draw.
  static const edit = IconData(0xe01e, fontFamily: _family);

  /// Star, or starred messages.
  static const star = IconData(0xe01f, fontFamily: _family);

  /// Starred.
  static const starOn = IconData(0xe020, fontFamily: _family);

  /// Pin.
  static const pin = IconData(0xe021, fontFamily: _family);

  /// Pinned.
  static const pinOn = IconData(0xe022, fontFamily: _family);

  /// Mark a chat as read.
  static const markRead = IconData(0xe023, fontFamily: _family);

  /// Mark a chat as unread.
  static const markUnread = IconData(0xe024, fontFamily: _family);

  /// Chats.
  static const chat = IconData(0xe025, fontFamily: _family);

  /// Notifications.
  static const bell = IconData(0xe026, fontFamily: _family);

  /// Muted, or notifications off.
  static const mute = IconData(0xe027, fontFamily: _family);

  /// Mute is on.
  static const muteOn = IconData(0xe028, fontFamily: _family);

  /// How long something lasts.
  static const duration = IconData(0xe029, fontFamily: _family);

  /// Days, weeks.
  static const calendar = IconData(0xe02a, fontFamily: _family);

  /// Attach.
  static const attach = IconData(0xe02b, fontFamily: _family);

  /// Emoji and stickers.
  static const emoji = IconData(0xe02c, fontFamily: _family);

  /// Back to the keyboard.
  static const keyboard = IconData(0xe02d, fontFamily: _family);

  /// Send.
  static const send = IconData(0xe02e, fontFamily: _family, matchTextDirection: true);

  /// Voice messages.
  static const mic = IconData(0xe02f, fontFamily: _family);

  /// Record.
  static const micOn = IconData(0xe030, fontFamily: _family);

  /// Camera.
  static const camera = IconData(0xe031, fontFamily: _family);

  /// No camera.
  static const cameraOff = IconData(0xe032, fontFamily: _family);

  /// A photo.
  static const photo = IconData(0xe033, fontFamily: _family);

  /// Several photos, the gallery, an album.
  static const photos = IconData(0xe034, fontFamily: _family);

  /// A photo that isn't there.
  static const photoGone = IconData(0xe035, fontFamily: _family);

  /// A video.
  static const video = IconData(0xe036, fontFamily: _family);

  /// A video, on a picture.
  static const videoOn = IconData(0xe037, fontFamily: _family);

  /// A video that isn't there.
  static const videoGone = IconData(0xe038, fontFamily: _family);

  /// Play.
  static const play = IconData(0xe039, fontFamily: _family);

  /// Pause.
  static const pause = IconData(0xe03a, fontFamily: _family);

  /// Crop.
  static const crop = IconData(0xe03b, fontFamily: _family);

  /// Normal quality, a smaller file.
  static const smaller = IconData(0xe03c, fontFamily: _family);

  /// High quality.
  static const hd = IconData(0xe03d, fontFamily: _family);

  /// Save to the phone, download.
  static const save = IconData(0xe03e, fontFamily: _family);

  /// Share outside the app.
  static const share = IconData(0xe03f, fontFamily: _family);

  /// Any other file.
  static const document = IconData(0xe040, fontFamily: _family);

  /// A text document.
  static const documentText = IconData(0xe041, fontFamily: _family);

  /// A PDF.
  static const documentPdf = IconData(0xe042, fontFamily: _family);

  /// A spreadsheet.
  static const documentTable = IconData(0xe043, fontFamily: _family);

  /// Slides.
  static const documentSlides = IconData(0xe044, fontFamily: _family);

  /// A zip.
  static const documentZip = IconData(0xe045, fontFamily: _family);

  /// A plain text file.
  static const documentPlain = IconData(0xe046, fontFamily: _family);

  /// Documents.
  static const folder = IconData(0xe047, fontFamily: _family);

  /// A group.
  static const group = IconData(0xe048, fontFamily: _family);

  /// A group, very small.
  static const groupOn = IconData(0xe049, fontFamily: _family);

  /// New group.
  static const newGroup = IconData(0xe04a, fontFamily: _family);

  /// Add a friend; friend requests.
  static const addPerson = IconData(0xe04b, fontFamily: _family);

  /// Remove from the group.
  static const removePerson = IconData(0xe04c, fontFamily: _family);

  /// Make admin.
  static const makeAdmin = IconData(0xe04d, fontFamily: _family);

  /// Remove admin.
  static const removeAdmin = IconData(0xe04e, fontFamily: _family);

  /// Friend code, version number.
  static const friendCode = IconData(0xe04f, fontFamily: _family);

  /// Scan a code.
  static const scan = IconData(0xe050, fontFamily: _family);

  /// Email.
  static const mail = IconData(0xe051, fontFamily: _family);

  /// Look in your mail.
  static const mailOpen = IconData(0xe052, fontFamily: _family);

  /// Sign out; leave a group.
  static const signOut = IconData(0xe053, fontFamily: _family, matchTextDirection: true);

  /// The recovery key.
  static const key = IconData(0xe054, fontFamily: _family);

  /// A friend's security code.
  static const shield = IconData(0xe055, fontFamily: _family);

  /// Locked, or can't be opened on this phone.
  static const lock = IconData(0xe056, fontFamily: _family);

  /// Unlocked.
  static const unlocked = IconData(0xe057, fontFamily: _family);

  /// The app lock PIN.
  static const pinCode = IconData(0xe058, fontFamily: _family);

  /// Fingerprint or face.
  static const fingerprint = IconData(0xe059, fontFamily: _family);

  /// Remove the last digit.
  static const backspace = IconData(0xe05a, fontFamily: _family);

  /// Show what is typed.
  static const show = IconData(0xe05b, fontFamily: _family);

  /// Hide what is typed.
  static const hide = IconData(0xe05c, fontFamily: _family);

  /// Privacy policy.
  static const policy = IconData(0xe05d, fontFamily: _family);

  /// History backup.
  static const historyBackup = IconData(0xe05e, fontFamily: _family);

  /// Getting chats back.
  static const restore = IconData(0xe05f, fontFamily: _family);

  /// Offline, paused, or couldn't load.
  static const offline = IconData(0xe060, fontFamily: _family);

  /// No internet.
  static const noInternet = IconData(0xe061, fontFamily: _family);

  /// Opening the backup.
  static const archive = IconData(0xe062, fontFamily: _family);

  /// The phone's own theme.
  static const themeAuto = IconData(0xe063, fontFamily: _family);

  /// Light theme.
  static const themeLight = IconData(0xe064, fontFamily: _family);

  /// Dark theme.
  static const themeDark = IconData(0xe065, fontFamily: _family);

  /// Black theme.
  static const themeBlack = IconData(0xe066, fontFamily: _family);

  /// App font.
  static const font = IconData(0xe067, fontFamily: _family);

  /// Diagnostics.
  static const bug = IconData(0xe068, fontFamily: _family);

  /// Self test.
  static const selfTest = IconData(0xe069, fontFamily: _family);
}
