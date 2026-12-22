import 'package:flutter/material.dart';

/// A large picture that is never a black hole while it downloads.
///
/// The [cover], which the TV already has from the poster row, is drawn dimmed
/// straight away. The [art] fades in over it once its first frame is ready. If
/// the art fails to load the cover simply stays.
class TvFadeInArt extends StatefulWidget {
  /// Creates the picture; either image may be null when a title lacks it.
  const TvFadeInArt({
    super.key,
    required this.art,
    required this.cover,
    required this.width,
    required this.height,
  });

  /// The sharp, wide picture.
  final ImageProvider? art;

  /// The stand-in, decoded tiny by the caller so it reads as a blur.
  final ImageProvider? cover;

  final double width;
  final double height;

  @override
  State<TvFadeInArt> createState() => _TvFadeInArtState();
}

/// Remembers whether the art has been painted, so swapping to a better picture
/// of the same title keeps the old one up until the new one is ready.
class _TvFadeInArtState extends State<TvFadeInArt> {
  bool _artShown = false;

  /// True once the art fully hides the cover, which is then no longer drawn.
  bool _coverHidden = false;

  void _hideCover() {
    if (mounted && !_coverHidden) setState(() => _coverHidden = true);
  }

  Widget _cover() {
    final cover = widget.cover;
    if (cover == null) return const SizedBox.expand();
    return Image(
      image: cover,
      fit: BoxFit.cover,
      alignment: Alignment.topCenter,
      width: widget.width,
      height: widget.height,
      filterQuality: FilterQuality.medium,
      // Dimmed in the draw itself rather than through an Opacity layer.
      opacity: const AlwaysStoppedAnimation(0.55),
      errorBuilder: (_, _, _) => const SizedBox.expand(),
    );
  }

  @override
  Widget build(BuildContext context) {
    final art = widget.art;
    return Stack(
      fit: StackFit.expand,
      children: [
        if (!_coverHidden) _cover(),
        if (art != null)
          Image(
            image: art,
            fit: BoxFit.cover,
            alignment: Alignment.topCenter,
            width: widget.width,
            height: widget.height,
            filterQuality: FilterQuality.medium,
            gaplessPlayback: true,
            frameBuilder: (_, child, frame, wasSynchronouslyLoaded) {
              if (wasSynchronouslyLoaded && !_artShown) {
                WidgetsBinding.instance.addPostFrameCallback(
                  (_) => _hideCover(),
                );
              }
              if (wasSynchronouslyLoaded || frame != null) _artShown = true;
              return AnimatedOpacity(
                opacity: _artShown ? 1 : 0,
                duration: const Duration(milliseconds: 300),
                onEnd: _hideCover,
                child: child,
              );
            },
            errorBuilder: (_, _, _) =>
                _coverHidden ? _cover() : const SizedBox.expand(),
          ),
      ],
    );
  }
}
