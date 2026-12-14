import 'package:flutter/material.dart';

import 'package:type_the_clipboard/core/target_window.dart';

/// The "which window?" bar, shown above every tab.
///
/// It lives in the shell rather than in each view because the target is global:
/// the AI tab reads it, OTP types into it, the Credentials tab matches against
/// its title. Duplicating the bar per tab would let the copies drift apart, and
/// a user who set a target on one tab would expect the others to honour it.
///
/// It exists so the whole feature is usable **without the keyboard**: the hotkey
/// records a target silently, and this shows it, changes it and releases it.
///
/// There is deliberately **no Read button here**. Reading a window is the AI
/// tab's job and it has its own button; a second copy in the bar was the same
/// call under a different name, and it left the user guessing which one had
/// the picture fallback when a window shows no copyable text.
class TargetBar extends StatelessWidget {
  final TargetWindow target;
  final bool busy;

  /// Chooses a new target. Must complete with the chosen handle, or `null`.
  final Future<int?> Function() onPick;

  const TargetBar({
    super.key,
    required this.target,
    required this.onPick,
    this.busy = false,
  });

  @override
  Widget build(BuildContext context) {
    final hasTarget = target.hasTarget;
    final accent =
        hasTarget ? const Color(0xFFA6E3A1) : const Color(0xFFF9E2AF);
    return Container(
      padding: const EdgeInsets.fromLTRB(8, 6, 6, 6),
      decoration: BoxDecoration(
        color: const Color(0xFF181825),
        border: Border(
          bottom: BorderSide(color: accent.withValues(alpha: 0.35)),
        ),
      ),
      child: Row(
        children: [
          Tooltip(
            message: hasTarget
                ? 'Typecraft reads from and types into this window'
                : 'No target yet: pick a window',
            child: Icon(
              hasTarget ? Icons.my_location : Icons.location_searching,
              size: 13,
              color: accent,
            ),
          ),
          const SizedBox(width: 6),
          Expanded(
            child: InkWell(
              onTap: busy ? null : () => onPick(),
              borderRadius: BorderRadius.circular(4),
              child: Tooltip(
                message: 'Change the target window',
                child: Text(
                  hasTarget
                      ? (target.title.isEmpty ? 'Target window' : target.title)
                      : 'No target window — pick one',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    color: hasTarget
                        ? const Color(0xFFCDD6F4)
                        : const Color(0xFFF9E2AF),
                    fontSize: 10,
                    fontWeight: FontWeight.bold,
                  ),
                ),
              ),
            ),
          ),
          const SizedBox(width: 4),
          _BarButton(
            icon: Icons.center_focus_strong,
            label: 'Pick',
            onTap: busy ? null : onPick,
          ),
          if (hasTarget)
            _BarButton(
              icon: Icons.link_off,
              label: 'Release',
              onTap: busy ? null : () => target.clear(),
            ),
        ],
      ),
    );
  }
}

class _BarButton extends StatelessWidget {
  final IconData icon;
  final String label;
  final VoidCallback? onTap;

  const _BarButton({
    required this.icon,
    required this.label,
    this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final active = onTap != null;
    return Tooltip(
      message: label,
      child: InkWell(
        onTap: active ? onTap : null,
        borderRadius: BorderRadius.circular(4),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 4),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                icon,
                size: 14,
                color: active
                    ? const Color(0xFFCDD6F4)
                    : const Color(0xFF585B70),
              ),
              const SizedBox(height: 1),
              Text(
                label,
                style: TextStyle(
                  fontSize: 8,
                  color: active
                      ? const Color(0xFFA6ADC8)
                      : const Color(0xFF585B70),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
