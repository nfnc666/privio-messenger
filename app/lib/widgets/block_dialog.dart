import 'package:flutter/material.dart';

import '../l10n/app_localizations.dart';
import '../theme/privio_colors.dart';

/// Asks whether [name] should be blocked. True only on the red button.
///
/// One dialog for the chat's menu and for a contact request in the list, so
/// what blocking is said to do is said once: the server drops what they send
/// afterwards and tells them nothing, and the words promise exactly that.
Future<bool> confirmBlock(BuildContext context, String name) async {
  final text = AppText.of(context);
  final yes = await showDialog<bool>(
    context: context,
    builder: (dialogContext) => AlertDialog(
      backgroundColor: PrivioColors.surface,
      title: Text(text.chatBlockTitle(name)),
      content: Text(text.chatBlockBody),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(dialogContext).pop(false),
          child: Text(text.commonCancel),
        ),
        FilledButton(
          style: FilledButton.styleFrom(backgroundColor: PrivioColors.danger),
          onPressed: () => Navigator.of(dialogContext).pop(true),
          child: Text(text.chatBlock),
        ),
      ],
    ),
  );
  return yes ?? false;
}
