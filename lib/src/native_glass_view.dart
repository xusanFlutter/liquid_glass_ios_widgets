import 'dart:async';
import 'dart:ui' as ui;

import 'package:collection/collection.dart';
import 'package:flutter/cupertino.dart' show CupertinoTheme;
import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import 'asset_icon.dart';
import 'types.dart';

const _paramsEquality = DeepCollectionEquality();

/// Whether native Liquid Glass platform views can be shown on this platform.
///
/// On every other platform the widgets render a Cupertino fallback.
bool get isNativeGlassPlatform =>
    !kIsWeb && defaultTargetPlatform == TargetPlatform.iOS;

/// Shared plumbing for widgets backed by a native iOS platform view.
///
/// Each view gets its own `liquid_glass_ios_widgets/view_<id>` channel.
/// Parameters are resent whenever [creationParams] or the theme brightness
/// changes, and native events are routed to [handleEvent].
///
/// The native view follows the Flutter theme's brightness rather than the
/// iOS system appearance, so it matches apps that pick their own theme mode.
///
/// While the enclosing route is covered or animating (a push, a pop, a back
/// swipe), the native view is replaced by a pixel snapshot of itself. Moving
/// a platform view every frame forces Flutter to re-composite it with extra
/// overlay layers, which is what makes route transitions stutter; a snapshot
/// is an ordinary Flutter image and animates at full frame rate.
///
/// A view that was just touched (the button that opened a sheet or a page) is
/// still swollen when its snapshot is taken, and would stay so for as long as
/// the route is covered. It fades into a second snapshot, taken as the touch
/// began, instead.
mixin NativeGlassViewMixin<T extends StatefulWidget> on State<T> {
  /// Last measured size per view type and parameters, so a new instance
  /// (e.g. the same tab bar on a freshly pushed page) starts at its real size
  /// instead of jumping once the native view reports it.
  static final _measuredSizes = <String, Size>{};

  MethodChannel? _channel;
  Map<String, Object?>? _sentParams;
  Brightness? _brightness;

  ModalRoute<Object?>? _route;
  bool _routeWasIdle = false;
  bool _capturingSnapshot = false;
  ui.Image? _snapshot;

  /// How far [_snapshot] extends past each edge of the native view, to keep
  /// the glass's shadow and press effect.
  double _snapshotMargin = 0;

  /// The view as it was pressed, fading into [_snapshot].
  ui.Image? _pressedSnapshot;

  /// How long the native press animation needs after the finger is lifted.
  static const _pressSettleDuration = Duration(milliseconds: 450);

  /// Whether [_snapshot] is shown without the glass's shadow. See [glassShape].
  bool _snapshotClipped = false;

  /// How long a pressed snapshot takes to fade into the one at rest.
  static const _releaseDuration = Duration(milliseconds: 250);

  /// Whether the native view is touched or still animating after a touch.
  bool _pressed = false;
  Timer? _pressTimer;

  /// The native view at rest, captured as the current touch began, and the
  /// parameters it had.
  Future<Map<String, Object?>?>? _restSnapshot;
  Map<String, Object?>? _restParams;

  late AssetBundle _bundle;
  double _pixelRatio = 1;

  /// PNG versions of the SVG files in [iconAssets], by asset name; null while
  /// they're loading.
  Map<String, Uint8List>? _svgIcons;

  /// Whether the native view has been put in the tree. It isn't until its SVG
  /// icons are loaded, so it never shows up without them.
  bool _nativeViewShown = false;

  /// Whether a forced sync is waiting for SVG icons.
  bool _forceNextSync = false;

  /// Size measured natively, used when the widget has no explicit size.
  Size? intrinsicSize;

  String get _sizeKey => '$viewType:${_paramsEquality.hash(creationParams)}';

  /// View type suffix registered on the iOS side, e.g. `button`.
  String get viewType;

  /// Complete parameter map describing the native view.
  Map<String, Object?> get creationParams;

  /// Flutter assets shown as icons. SVG files among them are drawn by Flutter
  /// and sent to the native view as images.
  Iterable<String> get iconAssets => const [];

  /// The size, in points, that [iconAssets] are scaled to fit.
  double get assetIconSize => 0;

  /// The shape of the glass, if it's known and fills the widget.
  ///
  /// Under a sheet or dialog, the snapshot is cut to it. The native shadow
  /// falls outside the widget, where Flutter would clip it to the widget's
  /// ancestors (e.g. a navigation bar), leaving a dark patch with a hard edge.
  LiquidGlassShape? get glassShape => null;

  /// Called for every event sent by the native view.
  void handleEvent(String method, Object? arguments) {}

  /// Sends the current [creationParams] to the native view.
  ///
  /// With [force], parameters are sent even if unchanged. Controlled widgets
  /// use it to revert native state when the parent rejects a change.
  void syncNativeView({bool force = false}) {
    final channel = _channel;
    if (channel == null) return;
    if (_svgIcons == null) {
      // Sent by [_updateSvgIcons] once the icons are loaded.
      _forceNextSync |= force;
      return;
    }
    final params = _nativeParams;
    final forced = force || _forceNextSync;
    _forceNextSync = false;
    if (!forced && _paramsEquality.equals(params, _sentParams)) return;
    _sentParams = params;
    channel.invokeMethod<void>('update', params);
  }

  /// Re-syncs after the parent had a chance to rebuild with the new value.
  void resyncAfterFrame() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) syncNativeView(force: true);
    });
  }

  /// [creationParams] plus the parameters shared by every native view.
  Map<String, Object?> get _nativeParams => {
    ...creationParams,
    'brightness': _brightness?.name,
    if (_svgIcons case final icons? when icons.isNotEmpty) 'svgIcons': icons,
  };

  /// Looks up the SVG icons, loading the missing ones.
  void _updateSvgIcons() {
    Map<String, Uint8List>? lookup() => SvgIconCache.lookup(
      iconAssets,
      size: assetIconSize,
      pixelRatio: _pixelRatio,
      bundle: _bundle,
    );

    _svgIcons = lookup();
    if (_svgIcons != null) return;
    unawaited(
      SvgIconCache.load(
        iconAssets,
        size: assetIconSize,
        pixelRatio: _pixelRatio,
        bundle: _bundle,
      ).then((_) {
        if (!mounted || _svgIcons != null) return;
        final icons = lookup();
        // Null if the icons changed meanwhile; that has its own load.
        if (icons == null) return;
        setState(() => _svgIcons = icons);
        syncNativeView();
      }),
    );
  }

  @override
  void initState() {
    super.initState();
    intrinsicSize = _measuredSizes[_sizeKey];
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    // Also registers a dependency, so theme changes call this again.
    _brightness = CupertinoTheme.brightnessOf(context);
    _bundle = DefaultAssetBundle.of(context);
    _pixelRatio = View.of(context).devicePixelRatio;
    _updateSvgIcons();
    // Likewise for the route becoming (or ceasing to be) the current one.
    _watchRoute(ModalRoute.of(context));
    _updateFrozen();
    syncNativeView();
  }

  @override
  void didUpdateWidget(covariant T oldWidget) {
    super.didUpdateWidget(oldWidget);
    _updateSvgIcons();
    syncNativeView();
  }

  @override
  void dispose() {
    _watchRoute(null);
    _pressTimer?.cancel();
    _channel?.setMethodCallHandler(null);
    _snapshot?.dispose();
    _pressedSnapshot?.dispose();
    super.dispose();
  }

  Widget buildNativeView({
    Set<Factory<OneSequenceGestureRecognizer>> gestureRecognizers = const {},
    PlatformViewHitTestBehavior hitTestBehavior =
        PlatformViewHitTestBehavior.opaque,
  }) {
    if (!_nativeViewShown && _svgIcons == null) return const SizedBox.expand();
    _nativeViewShown = true;
    final params = _nativeParams;
    final snapshot = _snapshot;
    final clipper = switch (glassShape) {
      final shape? when _snapshotClipped => _GlassClipper(
        shape,
        _snapshotMargin,
      ),
      _ => null,
    };
    return Stack(
      fit: StackFit.expand,
      clipBehavior: Clip.none,
      children: [
        // Offstage keeps the native view (and its state) alive while it's
        // hidden, it just isn't composited.
        Offstage(
          offstage: snapshot != null,
          child: Listener(
            onPointerDown: _onPointerDown,
            onPointerUp: _onPointerEnd,
            onPointerCancel: _onPointerEnd,
            child: UiKitView(
              viewType: 'liquid_glass_ios_widgets/$viewType',
              creationParams: params,
              creationParamsCodec: const StandardMessageCodec(),
              gestureRecognizers: gestureRecognizers,
              hitTestBehavior: hitTestBehavior,
              onPlatformViewCreated: (id) => _onPlatformViewCreated(id, params),
            ),
          ),
        ),
        if (snapshot != null)
          Positioned.fill(
            left: -_snapshotMargin,
            top: -_snapshotMargin,
            right: -_snapshotMargin,
            bottom: -_snapshotMargin,
            child: IgnorePointer(
              child: switch (_pressedSnapshot) {
                final pressed? => TweenAnimationBuilder(
                  tween: Tween<double>(begin: 0, end: 1),
                  duration: _releaseDuration,
                  curve: Curves.easeOut,
                  builder: (context, progress, _) => CustomPaint(
                    painter: _CrossfadePainter(
                      pressed,
                      snapshot,
                      progress,
                      clipper,
                    ),
                  ),
                ),
                null => ClipPath(
                  clipper: clipper,
                  clipBehavior: clipper == null ? Clip.none : Clip.antiAlias,
                  child: RawImage(image: snapshot, fit: BoxFit.fill),
                ),
              },
            ),
          ),
      ],
    );
  }

  void _watchRoute(ModalRoute<Object?>? route) {
    if (route == _route) return;
    _route?.animation?.removeStatusListener(_onRouteAnimationStatus);
    _route?.secondaryAnimation?.removeStatusListener(_onRouteAnimationStatus);
    _route = route;
    route?.animation?.addStatusListener(_onRouteAnimationStatus);
    route?.secondaryAnimation?.addStatusListener(_onRouteAnimationStatus);
  }

  void _onRouteAnimationStatus(AnimationStatus status) {
    if (mounted) _updateFrozen();
  }

  void _onPointerDown(PointerDownEvent event) {
    _pressTimer?.cancel();
    // Touched again before settling: the view isn't at rest now, and the
    // snapshot from the first touch is still there.
    if (!_pressed) {
      _restParams = _sentParams;
      _restSnapshot = _requestSnapshot();
    }
    _pressed = true;
  }

  void _onPointerEnd(PointerEvent event) {
    _pressTimer?.cancel();
    _pressTimer = Timer(_pressSettleDuration, () {
      _pressed = false;
      // Takes the snapshot [_captureSnapshot] held back, if any.
      _updateFrozen();
      _restSnapshot = null;
      _restParams = null;
    });
  }

  /// Whether the route itself is animating, usually away.
  bool get _routeIsMoving {
    final animation = _route?.animation;
    return animation != null && !animation.isCompleted;
  }

  /// Whether another page is moving over this one, as opposed to a sheet or
  /// dialog, under which the page stays put.
  bool get _routeIsPushedOver {
    final secondary = _route?.secondaryAnimation;
    return secondary != null && !secondary.isDismissed;
  }

  /// Whether the route is on top and not animating.
  bool get _routeIsIdle {
    final route = _route;
    if (route == null) return true;
    final animation = route.animation;
    final secondary = route.secondaryAnimation;
    return route.isCurrent &&
        (animation == null || animation.isCompleted) &&
        (secondary == null || secondary.isDismissed);
  }

  /// Switches between the live native view and its snapshot.
  void _updateFrozen() {
    if (_routeIsIdle) {
      _routeWasIdle = true;
      final snapshot = _snapshot;
      if (snapshot != null) {
        final pressed = _pressedSnapshot;
        setState(() => _snapshot = _pressedSnapshot = null);
        // Dispose once the native view is back on screen.
        WidgetsBinding.instance.addPostFrameCallback((_) {
          snapshot.dispose();
          pressed?.dispose();
        });
      }
    } else if (_routeWasIdle && _snapshot == null) {
      // A page still animating in has never been shown idle, so there is
      // nothing worth snapshotting yet; it stays live.
      unawaited(_captureSnapshot());
    }
  }

  /// The native view's current pixels, or null if it can't be captured.
  Future<Map<String, Object?>?> _requestSnapshot() async {
    try {
      return await _channel?.invokeMapMethod<String, Object?>('snapshot');
    } on PlatformException {
      return null;
    }
  }

  Future<void> _captureSnapshot() async {
    if (_channel == null || _capturingSnapshot) return;
    _capturingSnapshot = true;
    try {
      final current = await _requestSnapshot();
      // A view leaving with its own page (a back button) keeps its pressed
      // look; it's gone before the press would have played out.
      Map<String, Object?>? rest;
      if (_pressed && !_routeIsMoving) {
        rest = await _restSnapshot;
        // Outdated if the touch changed the view, e.g. its icon.
        if (!_paramsEquality.equals(_restParams, _sentParams)) rest = null;
        // Without it, the view stays live until the press has played out and
        // [_pressTimer] calls this again. Not under a moving page though: the
        // native shadow would be drawn on top of it.
        if (rest == null && !_routeIsPushedOver) return;
      }
      // Without a snapshot the native view simply stays live.
      if (current == null || !mounted || _routeIsIdle || _snapshot != null) {
        return;
      }
      final (image, restImage) = await (
        _decodePixels(current),
        rest == null ? Future<ui.Image?>.value() : _decodePixels(rest),
      ).wait;
      if (!mounted || _routeIsIdle || _snapshot != null) {
        image.dispose();
        restImage?.dispose();
        return;
      }
      setState(() {
        _snapshot = restImage ?? image;
        _pressedSnapshot = restImage == null ? null : image;
        _snapshotClipped = !_routeIsMoving && !_routeIsPushedOver;
        _snapshotMargin = (current['margin'] as num?)?.toDouble() ?? 0;
      });
    } finally {
      _capturingSnapshot = false;
    }
  }

  static Future<ui.Image> _decodePixels(Map<String, Object?> result) {
    final completer = Completer<ui.Image>();
    ui.decodeImageFromPixels(
      result['pixels']! as Uint8List,
      result['width']! as int,
      result['height']! as int,
      ui.PixelFormat.rgba8888,
      completer.complete,
    );
    return completer.future;
  }

  void _onPlatformViewCreated(int id, Map<String, Object?> params) {
    if (!mounted) return;
    _sentParams = params;
    _channel = MethodChannel('liquid_glass_ios_widgets/view_$id')
      ..setMethodCallHandler(_onNativeCall);
    // Parameters may have changed while the view was being created.
    syncNativeView();
  }

  Future<Object?> _onNativeCall(MethodCall call) async {
    if (!mounted) return null;
    if (call.method == 'intrinsicSize') {
      final size = call.arguments as Map<Object?, Object?>;
      final newSize = Size(
        (size['width'] as num).toDouble(),
        (size['height'] as num).toDouble(),
      );
      _measuredSizes[_sizeKey] = newSize;
      if (newSize != intrinsicSize) setState(() => intrinsicSize = newSize);
      return null;
    }
    handleEvent(call.method, call.arguments);
    return null;
  }
}

/// Cuts a snapshot, which extends [margin] past the glass, to the glass.
class _GlassClipper extends CustomClipper<Path> {
  const _GlassClipper(this.shape, this.margin);

  final LiquidGlassShape shape;
  final double margin;

  @override
  Path getClip(Size size) {
    final border = switch (shape.kind) {
      'circle' => const CircleBorder(),
      'rect' => RoundedSuperellipseBorder(
        borderRadius: BorderRadius.circular(shape.cornerRadius ?? 16),
      ),
      _ => const StadiumBorder(),
    };
    return border.getOuterPath((Offset.zero & size).deflate(margin));
  }

  @override
  bool shouldReclip(_GlassClipper oldClipper) =>
      shape != oldClipper.shape || margin != oldClipper.margin;
}

/// Fades [from] into [to], which is cut by [toClipper].
///
/// Adds the two up, as fading them separately would make the glass more
/// see-through halfway.
class _CrossfadePainter extends CustomPainter {
  const _CrossfadePainter(this.from, this.to, this.progress, this.toClipper);

  final ui.Image from;
  final ui.Image to;
  final double progress;
  final _GlassClipper? toClipper;

  @override
  void paint(Canvas canvas, Size size) {
    final bounds = Offset.zero & size;
    void draw(ui.Image image, double opacity, BlendMode blendMode) {
      if (opacity == 0) return;
      canvas.drawImageRect(
        image,
        Offset.zero & Size(image.width.toDouble(), image.height.toDouble()),
        bounds,
        Paint()
          ..color = Color.fromRGBO(0, 0, 0, opacity)
          ..blendMode = blendMode
          ..filterQuality = FilterQuality.medium,
      );
    }

    canvas.saveLayer(bounds, Paint());
    draw(from, 1 - progress, BlendMode.srcOver);
    if (toClipper case final clipper?) canvas.clipPath(clipper.getClip(size));
    draw(to, progress, BlendMode.plus);
    canvas.restore();
  }

  @override
  bool shouldRepaint(_CrossfadePainter oldDelegate) =>
      from != oldDelegate.from ||
      to != oldDelegate.to ||
      progress != oldDelegate.progress ||
      toClipper != oldDelegate.toClipper;
}

/// Lets horizontal drags and taps reach the native view even inside vertical
/// scrollables.
///
/// The tap recognizer is required: if every recognizer in the set rejects a
/// gesture (a drag recognizer rejects a plain tap), the platform view loses
/// the arena and never receives the touch.
final horizontalDragRecognizers = <Factory<OneSequenceGestureRecognizer>>{
  Factory<HorizontalDragGestureRecognizer>(HorizontalDragGestureRecognizer.new),
  Factory<TapGestureRecognizer>(TapGestureRecognizer.new),
};
