import 'package:fluent_ui/fluent_ui.dart';

/// 无极平滑滑动条：
/// - 不使用 `divisions`，拖动时手柄完全无极丝滑跟手，无卡顿跳格；
/// - 即使底层配置是有级离散值（如整数字号、TopK、步进值），拖动过程中滑块仍保持连续位置，
///   同时按 [snap] 实时将有效级数回写给 [onChanged]；外部通过按钮或快捷键修改值时自动同步。
class SmoothSlider extends StatefulWidget {
  const SmoothSlider({
    super.key,
    required this.value,
    required this.min,
    required this.max,
    required this.onChanged,
    this.snap,
    this.labelBuilder,
  });

  /// 当前外部已保存的值。
  final double value;
  final double min;
  final double max;

  /// 将连续拖动值映射为业务生效值；留空则直接使用连续值。
  final double Function(double raw)? snap;

  /// 拖动时气泡显示的格式化文案。
  final String Function(double snapped)? labelBuilder;

  /// 当映射后的有效业务值发生变化时触发。
  final ValueChanged<double> onChanged;

  @override
  State<SmoothSlider> createState() => _SmoothSliderState();
}

class _SmoothSliderState extends State<SmoothSlider> {
  late double _rawValue;
  late double _lastSnapped;
  bool _dragging = false;

  double _applySnap(double v) => widget.snap != null ? widget.snap!(v) : v;

  @override
  void initState() {
    super.initState();
    _rawValue = widget.value.clamp(widget.min, widget.max);
    _lastSnapped = _applySnap(_rawValue);
  }

  @override
  void didUpdateWidget(covariant SmoothSlider oldWidget) {
    super.didUpdateWidget(oldWidget);
    final incoming = widget.value.clamp(widget.min, widget.max);
    final incomingSnapped = _applySnap(incoming);
    // 仅当外部值真实变化（如点击重置或快捷键）且非当前连续拖动造成的同级回写时同步滑块位置
    if (!_dragging && (incomingSnapped - _lastSnapped).abs() > 1e-6) {
      _rawValue = incoming;
      _lastSnapped = incomingSnapped;
    } else if (_rawValue < widget.min || _rawValue > widget.max) {
      _rawValue = _rawValue.clamp(widget.min, widget.max);
    }
  }

  @override
  Widget build(BuildContext context) {
    final snapped = _applySnap(_rawValue);
    return Slider(
      min: widget.min,
      max: widget.max,
      value: _rawValue.clamp(widget.min, widget.max),
      label: widget.labelBuilder?.call(snapped),
      onChangeStart: (_) => _dragging = true,
      onChanged: (v) {
        final clamped = v.clamp(widget.min, widget.max);
        final nextSnapped = _applySnap(clamped);
        setState(() {
          _rawValue = clamped;
        });
        if ((nextSnapped - _lastSnapped).abs() > 1e-6) {
          _lastSnapped = nextSnapped;
          widget.onChanged(nextSnapped);
        }
      },
      onChangeEnd: (v) {
        _dragging = false;
        final clamped = v.clamp(widget.min, widget.max);
        final nextSnapped = _applySnap(clamped);
        if ((nextSnapped - _lastSnapped).abs() > 1e-6) {
          _lastSnapped = nextSnapped;
          widget.onChanged(nextSnapped);
        }
      },
    );
  }
}
