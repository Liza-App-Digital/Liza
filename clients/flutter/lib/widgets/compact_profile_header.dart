import 'package:flutter/material.dart';

/// Общая компоновка профиля в настройках и шапки в деталях чата.
class CompactProfileHeader extends StatelessWidget {
  const CompactProfileHeader({
    required this.avatarBuilder,
    required this.avatarTooltip,
    required this.onEditAvatar,
    required this.title,
    required this.subtitle,
    super.key,
  });

  final Widget Function(double size) avatarBuilder;
  final String avatarTooltip;
  final VoidCallback? onEditAvatar;
  final Widget title;
  final Widget subtitle;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return LayoutBuilder(
      builder: (context, constraints) {
        final size = constraints.maxWidth < 360 ? 64.0 : 72.0;
        return Padding(
          padding: const EdgeInsetsDirectional.fromSTEB(16, 6, 8, 6),
          child: Row(
            children: [
              Stack(
                children: [
                  Padding(
                    padding: const EdgeInsetsDirectional.fromSTEB(0, 8, 10, 8),
                    child: avatarBuilder(size),
                  ),
                  if (onEditAvatar != null)
                    PositionedDirectional(
                      bottom: 0,
                      end: 0,
                      // Угол зоны нажатия не должен перекрывать центр фото.
                      child: ClipOval(
                        child: IconButton(
                          tooltip: avatarTooltip,
                          onPressed: onEditAvatar,
                          style: IconButton.styleFrom(
                            fixedSize: const Size.square(44),
                            tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                            padding: EdgeInsets.zero,
                          ),
                          icon: Container(
                            width: 32,
                            height: 32,
                            decoration: BoxDecoration(
                              shape: BoxShape.circle,
                              color: colors.primary,
                              border: Border.all(
                                color: colors.surface,
                                width: 2,
                              ),
                            ),
                            child: Icon(
                              Icons.camera_alt_outlined,
                              size: 16,
                              color: colors.onPrimary,
                            ),
                          ),
                        ),
                      ),
                    ),
                ],
              ),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [title, subtitle],
                ),
              ),
            ],
          ),
        );
      },
    );
  }
}
