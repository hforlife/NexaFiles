import 'package:flutter/material.dart';
import '../../app/theme/design_tokens.dart';

class SelectionAction {
  const SelectionAction(this.icon, this.label, this.onTap);
  final IconData icon;
  final String label;
  final VoidCallback onTap;
}

/// Floating ink bar replacing the dock while items are selected.
class SelectionActionBar extends StatelessWidget {
  const SelectionActionBar({super.key, required this.actions});
  final List<SelectionAction> actions;

  @override
  Widget build(BuildContext context) {
    final s = context.surfaces;
    Widget action(IconData icon, String label, VoidCallback onTap) => Expanded(
      child: Semantics(
        button: true,
        label: label,
        excludeSemantics: true,
        child: InkWell(
          borderRadius: BorderRadius.circular(AppRadius.pill),
          onTap: onTap,
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Icon(icon, color: s.canvas, size: 22),
              const SizedBox(height: 3),
              Text(
                label,
                maxLines: 1,
                style: TextStyle(
                  fontFamily: AppFonts.body,
                  fontSize: 11.5,
                  fontWeight: FontWeight.w700,
                  color: s.canvas.withValues(alpha: .85),
                ),
              ),
            ],
          ),
        ),
      ),
    );
    return SafeArea(
      top: false,
      minimum: const EdgeInsets.fromLTRB(16, 0, 16, 12),
      child: Material(
        color: s.ink,
        elevation: 8,
        shadowColor: Colors.black45,
        shape: const StadiumBorder(),
        child: SizedBox(
          height: 66,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 8),
            child: Row(
              children: [
                for (final a in actions) action(a.icon, a.label, a.onTap),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
