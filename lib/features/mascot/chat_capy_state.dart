import 'offline_bath_banner.dart' show BathPhase;

/// What the capybara in a chat shows (spec docs/design/pages/chat-capybara.md,
/// "All states, and which one wins"). Names = the files in assets/mascot/chat.
enum ChatCapyFace { rest, awake, bath, happy, worried, hidden }

enum ChatCapyButton { retry, show }

typedef ChatCapyLine = ({String title, String? detail, ChatCapyButton? button});

typedef ChatCapyState = ({
  ChatCapyFace face,

  /// The number or the "!" beside it.
  String? sign,

  /// Under the button for a few seconds.
  String? words,

  /// The menu's last row.
  ChatCapyLine? line,

  /// For TalkBack, after "Chat options".
  String spoken,
});

/// The highest true state wins. [phase] is already late by the 2 seconds that
/// offline needs to count.
ChatCapyState chatCapyState({
  BathPhase phase = BathPhase.hidden,
  int waiting = 0,
  int failed = 0,
  bool messagesHidden = false,
  bool menuOpen = false,
  bool friendTyping = false,
}) {
  final (ChatCapyFace face, String? sign, String? words, ChatCapyLine? line) =
      switch (phase) {
    BathPhase.offline => (
        ChatCapyFace.bath,
        waiting > 0 ? _number(waiting) : null,
        "You're offline. Messages will send when you're back.",
        (
          title: "You're offline",
          detail: switch ((waiting, failed)) {
            (0, 0) => 'Messages will send later',
            (0, _) => "$failed didn't send",
            (_, 0) => '${_messages(waiting)} waiting',
            _ => "$waiting waiting, $failed didn't send",
          },
          button: ChatCapyButton.retry,
        ),
      ),
    _ when failed > 0 => (
        ChatCapyFace.worried,
        '!',
        null,
        (
          title: "${_messages(failed)} didn't send",
          detail: null,
          button: ChatCapyButton.show,
        ),
      ),
    BathPhase.sending => (
        ChatCapyFace.bath,
        _number(waiting),
        'Back online. Sending $waiting…',
        (
          title: 'Back online',
          detail: 'Sending ${_messages(waiting)}',
          button: null,
        ),
      ),
    BathPhase.done => (ChatCapyFace.happy, null, 'All sent.', null),
    BathPhase.hidden => (
        menuOpen || friendTyping ? ChatCapyFace.awake : ChatCapyFace.rest,
        null,
        null,
        null,
      ),
  };
  return (
    face: messagesHidden ? ChatCapyFace.hidden : face,
    sign: sign,
    words: words,
    line: line,
    spoken: [
      if (messagesHidden) 'Messages hidden',
      if (line != null) line.title,
      if (line?.detail case final d?) d,
      if (phase == BathPhase.done && failed == 0) 'All sent',
    ].join(', '),
  );
}

String _messages(int n) => n == 1 ? '1 message' : '$n messages';
String _number(int n) => n > 99 ? '99+' : '$n';
