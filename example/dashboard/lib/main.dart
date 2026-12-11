// shortcut: material.dart is deprecated after Flutter 3.47 for material_ui;
// every file that imports it ignores that on the import line until the
// dashboard moves to material_ui.
// ignore: deprecated_member_use
import 'package:flutter/material.dart';

import 'src/app.dart';

export 'src/app.dart' show DashboardApp;

void main() => runApp(const DashboardApp());
