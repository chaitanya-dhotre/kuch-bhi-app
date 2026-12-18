import '../../../core/constants/app_strings.dart';
import '../../../domain/entities/message.dart';

/// §8 (D-21): a placeholder that waits for a resend gives up after 7 days.
const kWaitingGiveUp = Duration(days: 7);

const kCouldNotDeliverCopy = "This message couldn't be delivered";

const _waitingReasons = {
  'no_session',
  'invalid_prekey',
  'no_sender_key',
  'chain_behind',
  'no_legacy_key',
};

/// The bubble line for [message]'s decrypt reason (signal P4), or null.
/// MessageBodyText draws it in place of the body (the waiting bubble):
/// "Waiting for this message. It will appear when Ravi opens the app" turns
/// into "This message couldn't be delivered" 7 days after the message.
String? messageReasonText(Message message, String sender, {DateTime? now}) {
  final reason = message.decryptReason;
  if (_waitingReasons.contains(reason) &&
      (now ?? DateTime.now()).difference(message.createdAt) > kWaitingGiveUp) {
    return kCouldNotDeliverCopy;
  }
  return decryptReasonText(reason, sender);
}
