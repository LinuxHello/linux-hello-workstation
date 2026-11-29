#!/usr/bin/env bash
# Spike 0450 (linux-hello#450), never shipped: builds the smallest System Settings module of
# Linux Hello in the desktop VM with g++, moc and rcc, no CMake. Needs libkf6kcmutils-dev,
# libkf6coreaddons-dev, qt6-base-dev and qt6-declarative-dev. Run it in the VM: bash build.sh
set -euo pipefail
cd "$(dirname "$0")"
L=/usr/lib/qt6/libexec
$L/moc -I/usr/include/KF6/KCMUtilsQuick -I/usr/include/KF6/KCMUtilsCore -I/usr/include/KF6/KCoreAddons -I/usr/include/x86_64-linux-gnu/qt6 -I/usr/include/x86_64-linux-gnu/qt6/QtCore kcm_linuxhello.cpp -o kcm_linuxhello.moc
$L/rcc kcm.qrc -o qrc_kcm.cpp
flags=$(pkg-config --cflags Qt6Core Qt6Qml Qt6Quick 2>/dev/null || echo "-I/usr/include/x86_64-linux-gnu/qt6 -I/usr/include/x86_64-linux-gnu/qt6/QtCore -I/usr/include/x86_64-linux-gnu/qt6/QtQml -I/usr/include/x86_64-linux-gnu/qt6/QtGui -I/usr/include/x86_64-linux-gnu/qt6/QtQuick")
g++ -std=c++20 -fPIC -shared -O2 $flags -I/usr/include/KF6/KCMUtilsQuick -I/usr/include/KF6/KCMUtilsCore -I/usr/include/KF6/KCMUtils -I/usr/include/KF6/KCoreAddons -I. \
  kcm_linuxhello.cpp qrc_kcm.cpp -o kcm_linuxhello.so \
  -lKF6KCMUtilsQuick -lKF6KCMUtilsCore -lKF6CoreAddons -lQt6Qml -lQt6Core -Wl,-z,relro,-z,now
ls -la kcm_linuxhello.so
