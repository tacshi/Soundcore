import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';

import '../../audio/recording_highlights.dart';
import '../../state/recorder_controller.dart';
import '../../theme/app_theme.dart';

/// Compact play controls for a **local** exported file.
class InlinePlayer extends StatefulWidget {
  const InlinePlayer({super.key, required this.path, this.fileId, this.onClip});

  final String path;
  final int? fileId;

  /// Opens the clip editor. When null the clip button is hidden.
  final VoidCallback? onClip;

  @override
  State<InlinePlayer> createState() => _InlinePlayerState();
}

class _InlinePlayerState extends State<InlinePlayer> {
  Future<List<int>>? _highlights;
  double? _scrubProgress;

  @override
  void initState() {
    super.initState();
    _loadHighlights();
  }

  @override
  void didUpdateWidget(covariant InlinePlayer oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.path != widget.path || oldWidget.fileId != widget.fileId) {
      _scrubProgress = null;
      _loadHighlights();
    }
  }

  void _loadHighlights() {
    final fileId = widget.fileId;
    _highlights = fileId == null
        ? null
        : readRecordingHighlights(widget.path, fileId);
  }

  static String _fmt(Duration d) {
    final total = d.inSeconds.abs();
    final h = total ~/ 3600;
    final m = ((total % 3600) ~/ 60).toString().padLeft(2, '0');
    final s = (total % 60).toString().padLeft(2, '0');
    return h > 0 ? '$h:$m:$s' : '$m:$s';
  }

  static String _speedLabel(double s) {
    if (s == s.roundToDouble()) return '${s.toInt()}×';
    return '$s×';
  }

  @override
  Widget build(BuildContext context) {
    final path = widget.path;
    final fileId = widget.fileId;
    final c = context.watch<RecorderController>();
    final loaded = c.playingPath == path;
    final playing = loaded && c.isPlaying;
    final totalDuration = loaded && c.duration > Duration.zero
        ? c.duration
        : c.localDurationForPath(path);
    final canSeek =
        loaded && (c.duration > Duration.zero || c.position > Duration.zero);
    final progress = (_scrubProgress ?? (loaded ? c.playbackProgress : 0.0))
        .clamp(0.0, 1.0);
    final displayPosition = _scrubProgress != null && totalDuration != null
        ? Duration(
            milliseconds: (_scrubProgress! * totalDuration.inMilliseconds)
                .round(),
          )
        : (loaded ? c.position : Duration.zero);
    final nonDefaultSpeed = (c.playbackSpeed - 1.0).abs() > 0.01;

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (_highlights != null)
          FutureBuilder<List<int>>(
            future: _highlights,
            builder: (context, snapshot) {
              final marks = snapshot.data;
              if (snapshot.connectionState != ConnectionState.done ||
                  marks == null ||
                  marks.isEmpty) {
                return const SizedBox.shrink();
              }
              return Padding(
                padding: const EdgeInsets.only(bottom: 4),
                child: SingleChildScrollView(
                  scrollDirection: Axis.horizontal,
                  child: Row(
                    children: [
                      const Text(
                        '重点标记',
                        style: TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.w600,
                          color: AppColors.textSecondary,
                        ),
                      ),
                      const SizedBox(width: 8),
                      for (final offset in marks)
                        Padding(
                          padding: const EdgeInsets.only(right: 6),
                          child: ActionChip(
                            visualDensity: VisualDensity.compact,
                            padding: const EdgeInsets.symmetric(horizontal: 4),
                            avatar: Container(
                              width: 6,
                              height: 6,
                              decoration: const BoxDecoration(
                                color: AppColors.mint,
                                shape: BoxShape.circle,
                              ),
                            ),
                            label: Text(
                              '${_fmt(Duration(milliseconds: offset))}.'
                              '${(offset % 1000 ~/ 10).toString().padLeft(2, '0')}',
                              style: const TextStyle(
                                fontSize: 12,
                                fontFeatures: [FontFeature.tabularFigures()],
                              ),
                            ),
                            onPressed: canSeek
                                ? () => c.seekTo(Duration(milliseconds: offset))
                                : null,
                          ),
                        ),
                    ],
                  ),
                ),
              );
            },
          ),
        SliderTheme(
          data: SliderTheme.of(context).copyWith(
            trackHeight: 4,
            thumbShape: const RoundSliderThumbShape(
              enabledThumbRadius: 6,
              elevation: 2,
            ),
            overlayShape: const RoundSliderOverlayShape(overlayRadius: 14),
            activeTrackColor: AppColors.accent,
            inactiveTrackColor: AppColors.border,
            thumbColor: AppColors.accent,
            overlayColor: AppColors.accent.withValues(alpha: 0.14),
          ),
          child: Slider(
            padding: const EdgeInsets.symmetric(vertical: 8),
            value: progress,
            onChangeStart: canSeek
                ? (v) => setState(() => _scrubProgress = v)
                : null,
            onChanged: canSeek
                ? (v) => setState(() => _scrubProgress = v)
                : null,
            onChangeEnd: canSeek
                ? (v) {
                    setState(() => _scrubProgress = null);
                    final totalMs = c.duration.inMilliseconds > 0
                        ? c.duration.inMilliseconds
                        : 1;
                    c.seekTo(Duration(milliseconds: (v * totalMs).round()));
                  }
                : null,
          ),
        ),
        Row(
          children: [
            Text(
              _fmt(displayPosition),
              style: const TextStyle(
                fontSize: 11,
                fontWeight: FontWeight.w500,
                color: AppColors.textSecondary,
                fontFeatures: [FontFeature.tabularFigures()],
              ),
            ),
            const Spacer(),
            if (totalDuration != null && totalDuration > Duration.zero)
              Text(
                _fmt(totalDuration),
                style: const TextStyle(
                  fontSize: 11,
                  fontWeight: FontWeight.w500,
                  color: AppColors.textMuted,
                  fontFeatures: [FontFeature.tabularFigures()],
                ),
              ),
          ],
        ),
        const SizedBox(height: 6),
        Row(
          children: [
            // Left anchor: playback speed pill.
            SizedBox(
              width: 52,
              child: Align(
                alignment: Alignment.centerLeft,
                child: PopupMenuButton<double>(
                  tooltip: '播放速度',
                  initialValue: c.playbackSpeed,
                  onSelected: (speed) {
                    HapticFeedback.selectionClick();
                    c.setPlaybackSpeed(speed);
                  },
                  itemBuilder: (_) => [
                    for (final speed in RecorderController.playbackSpeeds)
                      PopupMenuItem(
                        value: speed,
                        child: Row(
                          mainAxisAlignment: MainAxisAlignment.spaceBetween,
                          children: [
                            Text(
                              _speedLabel(speed),
                              style: TextStyle(
                                fontWeight: speed == c.playbackSpeed
                                    ? FontWeight.w700
                                    : FontWeight.w400,
                                color: speed == c.playbackSpeed
                                    ? AppColors.accent
                                    : AppColors.textPrimary,
                              ),
                            ),
                            if (speed == c.playbackSpeed)
                              const Icon(
                                Icons.check_rounded,
                                size: 18,
                                color: AppColors.accent,
                              ),
                          ],
                        ),
                      ),
                  ],
                  child: SizedBox(
                    height: 48,
                    child: Center(
                      widthFactor: 1,
                      child: AnimatedContainer(
                        duration: const Duration(milliseconds: 160),
                        constraints: const BoxConstraints(
                          minWidth: 46,
                          minHeight: 34,
                        ),
                        padding: const EdgeInsets.symmetric(
                          horizontal: 10,
                          vertical: 6,
                        ),
                        decoration: BoxDecoration(
                          color: nonDefaultSpeed
                              ? AppColors.accentSoft
                              : AppColors.bgElevated,
                          borderRadius: BorderRadius.circular(999),
                        ),
                        child: Text(
                          _speedLabel(c.playbackSpeed),
                          textAlign: TextAlign.center,
                          style: TextStyle(
                            fontWeight: FontWeight.w700,
                            fontSize: 13,
                            color: nonDefaultSpeed
                                ? AppColors.accent
                                : AppColors.textPrimary,
                            fontFeatures: const [FontFeature.tabularFigures()],
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
            // Center: balanced transport controls.
            Expanded(
              child: Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  _TransportIconBtn(
                    icon: Icons.replay_5_rounded,
                    tooltip: '后退 5 秒',
                    onPressed: canSeek
                        ? () => c.seekBy(const Duration(seconds: -5))
                        : null,
                  ),
                  const SizedBox(width: 8),
                  DecoratedBox(
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      boxShadow: [
                        BoxShadow(
                          color: AppColors.accent.withValues(alpha: 0.28),
                          blurRadius: 12,
                          offset: const Offset(0, 4),
                        ),
                      ],
                    ),
                    child: Material(
                      color: AppColors.accent,
                      shape: const CircleBorder(),
                      child: InkWell(
                        customBorder: const CircleBorder(),
                        onTap: () => c.playExported(path, fileId: fileId),
                        child: SizedBox(
                          width: 54,
                          height: 54,
                          child: Tooltip(
                            message: playing ? '暂停播放' : '播放录音',
                            child: Icon(
                              playing
                                  ? Icons.pause_rounded
                                  : Icons.play_arrow_rounded,
                              color: Colors.white,
                              size: 30,
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  _TransportIconBtn(
                    icon: Icons.forward_5_rounded,
                    tooltip: '前进 5 秒',
                    onPressed: canSeek
                        ? () => c.seekBy(const Duration(seconds: 5))
                        : null,
                  ),
                ],
              ),
            ),
            // Right anchor: clip editor button (or symmetric spacer).
            SizedBox(
              width: 52,
              child: widget.onClip == null
                  ? const SizedBox.shrink()
                  : Align(
                      alignment: Alignment.centerRight,
                      child: Tooltip(
                        message: '剪辑录音',
                        child: InkWell(
                          key: const ValueKey('inline-player-clip'),
                          borderRadius: BorderRadius.circular(999),
                          onTap: widget.onClip,
                          child: SizedBox(
                            width: 48,
                            height: 48,
                            child: Center(
                              child: Container(
                                width: 44,
                                height: 34,
                                decoration: BoxDecoration(
                                  color: AppColors.accentSoft,
                                  borderRadius: BorderRadius.circular(999),
                                ),
                                child: const Icon(
                                  Icons.content_cut_rounded,
                                  size: 18,
                                  color: AppColors.accent,
                                ),
                              ),
                            ),
                          ),
                        ),
                      ),
                    ),
            ),
          ],
        ),
      ],
    );
  }
}

class _TransportIconBtn extends StatelessWidget {
  const _TransportIconBtn({
    required this.icon,
    required this.tooltip,
    this.onPressed,
  });

  final IconData icon;
  final String tooltip;
  final VoidCallback? onPressed;

  @override
  Widget build(BuildContext context) {
    return Tooltip(
      message: tooltip,
      child: IconButton(
        onPressed: onPressed,
        icon: Icon(icon, size: 28),
        color: onPressed == null ? AppColors.textMuted : AppColors.textPrimary,
        constraints: const BoxConstraints(minWidth: 48, minHeight: 48),
      ),
    );
  }
}
