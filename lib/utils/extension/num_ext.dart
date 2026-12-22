import 'dart:math' show pow;

import 'package:flutter/widgets.dart' show BuildContext, MediaQuery;

const unitArr = ['B', 'K', 'M', 'G', 'T', 'P'];

extension ImageExtension on num {
  int? cacheSize(BuildContext context) {
    // 无约束布局（width: double.infinity）会让乘法得到 Infinity/NaN，
    // 直接 round() 会抛「Infinity or NaN toInt」把整棵图片子树打挂。
    if (!isFinite || this <= 0) {
      return null;
    }
    final size = (this * MediaQuery.devicePixelRatioOf(context)).round();
    return size > 0 ? size : null;
  }

  String get formatSize {
    var value = this;
    int index = 0;
    while (value >= 1024) {
      index++;
      value = value / 1024;
      if (index == unitArr.length - 1) break;
    }
    return '${value.toStringAsFixed(2)}${unitArr[index]}';
  }
}

extension IntExt on int? {
  int? operator +(int other) => this == null ? null : this! + other;
  int? operator -(int other) => this == null ? null : this! - other;
}

extension DoubleExt on double {
  double toPrecision(int fractionDigits) {
    final mod = pow(10, fractionDigits).toDouble();
    return (this * mod).roundToDouble() / mod;
  }

  bool equals(double other, [double epsilon = 1e-10]) =>
      (this - other).abs() < epsilon;

  double lerp(double a, double b) {
    assert(
      a.isFinite,
      'Cannot interpolate between finite and non-finite values',
    );
    assert(
      b.isFinite,
      'Cannot interpolate between finite and non-finite values',
    );
    assert(isFinite, 't must be finite when interpolating between values');
    return a * (1.0 - this) + b * this;
  }
}
