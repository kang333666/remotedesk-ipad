import 'dart:math' as math;
import 'dart:ui';

class RemoteCanvasLayout {
  final Size viewport;
  final Size remoteSize;
  final double baseScale;
  final double effectiveScale;
  final Rect destRect;

  const RemoteCanvasLayout({
    required this.viewport,
    required this.remoteSize,
    required this.baseScale,
    required this.effectiveScale,
    required this.destRect,
  });

  static RemoteCanvasLayout compute({
    required Size viewport,
    required Size remoteSize,
    required double zoom,
    required Offset pan,
  }) {
    final safeW = remoteSize.width <= 0 ? 1920.0 : remoteSize.width;
    final safeH = remoteSize.height <= 0 ? 1080.0 : remoteSize.height;
    final vw = viewport.width <= 0 ? 1.0 : viewport.width;
    final vh = viewport.height <= 0 ? 1.0 : viewport.height;

    final fitScale = math.min(vw / safeW, vh / safeH);
    final clampedZoom = zoom.clamp(1.0, 4.5);
    final scale = fitScale * clampedZoom;

    final drawW = safeW * scale;
    final drawH = safeH * scale;

    final maxPanX = math.max(0.0, (drawW - vw) / 2.0);
    final maxPanY = math.max(0.0, (drawH - vh) / 2.0);
    final clampedPan = Offset(
      pan.dx.clamp(-maxPanX, maxPanX),
      pan.dy.clamp(-maxPanY, maxPanY),
    );

    final left = (vw - drawW) / 2.0 + clampedPan.dx;
    final top = (vh - drawH) / 2.0 + clampedPan.dy;

    return RemoteCanvasLayout(
      viewport: viewport,
      remoteSize: Size(safeW, safeH),
      baseScale: fitScale,
      effectiveScale: scale,
      destRect: Rect.fromLTWH(left, top, drawW, drawH),
    );
  }

  Offset viewportToRemote(Offset localPos) {
    final rx = ((localPos.dx - destRect.left) / effectiveScale)
        .clamp(0.0, math.max(0.0, remoteSize.width - 1.0))
        .toDouble();
    final ry = ((localPos.dy - destRect.top) / effectiveScale)
        .clamp(0.0, math.max(0.0, remoteSize.height - 1.0))
        .toDouble();
    return Offset(rx, ry);
  }

  Offset remoteToViewport(Offset remotePos) {
    return Offset(
      destRect.left + remotePos.dx * effectiveScale,
      destRect.top + remotePos.dy * effectiveScale,
    );
  }
}

class RemoteInputMath {
  static Offset applyTrackpadDelta({
    required Offset current,
    required Offset fingerDelta,
    required Size remoteSize,
    double sensitivity = 1.35,
  }) {
    final speed = fingerDelta.distance;
    // Gentle 1:1 precision at slow finger speeds; smooth ballistic boost on fast swipes
    final accel = speed < 3.0 ? 1.0 : (1.0 + math.min(1.6, (speed - 3.0) * 0.055));
    final factor = sensitivity * accel;

    final maxX = math.max(0.0, remoteSize.width - 1.0);
    final maxY = math.max(0.0, remoteSize.height - 1.0);

    return Offset(
      (current.dx + fingerDelta.dx * factor).clamp(0.0, maxX),
      (current.dy + fingerDelta.dy * factor).clamp(0.0, maxY),
    );
  }
}
