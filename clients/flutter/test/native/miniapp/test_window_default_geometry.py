"""Исполнимый host-страж единой дефолтной геометрии C++ и Swift.

WinAPI/screenArea заменены моделями; это НЕ native ОС/Flutter runtime.
С 14.12.2026 все три вида отдельных окон (miniApp, widget, html) разделяют
единую политику геометрии: дефолт по рамке Лизы (fallback 960×700), минимум
393×520 dp; прежняя legacy-ветка HTML 90%/800×600 снята.
ledger:RL-miniapp-detached-window
ledger:RL-widget-expanded-window
ledger:RL-liza-liquid-page
"""
from pathlib import Path
import re
import shutil
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[5]
WINDOWS = ROOT / 'clients/flutter/windows/runner/mini_app_window_channel.cpp'
MACOS = ROOT / 'clients/flutter/macos/Runner/MainFlutterWindow.swift'


def function(source, signature):
    """Извлекаем именно тело production-функции, без копии алгоритма."""
    start = source.index(signature)
    opening = source.index('{', start)
    depth = 1
    end = opening + 1
    while depth:
        depth += (source[end] == '{') - (source[end] == '}')
        end += 1
    return source[start:end]


class DefaultGeometryTest(unittest.TestCase):
    def compile_and_run(self, compiler, source, extension, flags):
        self.assertIsNotNone(compiler, f'Нужен host compiler {extension}')
        with tempfile.TemporaryDirectory() as directory:
            file = Path(directory) / ('guard.' + extension)
            binary = Path(directory) / 'guard'
            file.write_text(source)
            compiled = subprocess.run([compiler, *flags, str(file), '-o', str(binary)],
                                      capture_output=True, text=True, timeout=60)
            self.assertEqual(compiled.returncode, 0, compiled.stderr)
            run = subprocess.run([str(binary)], capture_output=True, text=True, timeout=10)
            self.assertEqual(run.returncode, 0, run.stdout + run.stderr)

    def test_windows_shared_default_frame_and_minimum_across_all_kinds(self):
        source = WINDOWS.read_text()
        self.assertNotIn('RECT DefaultFrame(', source)
        self.assertNotIn('SIZE FitWindowSize(', source)
        constants = '\n'.join(re.findall(r'constexpr int kMiniAppMin(?:Width|Height) = \d+;', source))
        functions = '\n'.join(function(source, signature) for signature in [
            'RECT WorkArea(', 'RECT MiniAppVisibleArea(', 'SIZE MiniAppAvailableSize(',
            'SIZE MinimumWindowSize(', 'RECT MiniAppDefaultFrame(',
            'RECT PresentationFrame(', 'bool HasMonitorPlacement(', 'void PlaceDefault(',
        ])
        prefix = r'''
#include <algorithm>
#include <cassert>
#include <cmath>
#include <cstdint>
#include <map>
#include <optional>
#include <string>
#include <vector>
using LONG=int; using UINT=unsigned; using HWND=int; using HMONITOR=void*;
struct RECT { LONG left,top,right,bottom; };
struct SIZE { LONG cx,cy; };
struct MONITORINFO { UINT cbSize; RECT rcWork; };
constexpr UINT MONITOR_DEFAULTTOPRIMARY=1, MONITOR_DEFAULTTONEAREST=2, SWP_NOZORDER=1, SWP_NOACTIVATE=2, SWP_NOSIZE=4;
struct GeometryBinding { std::string account; std::string kind; int64_t generation=0; };
struct PreferredSize { double width; double height; };
struct PreferredPosition { double x; double y; };
struct MonitorPlacement { wchar_t monitor[256]{}; PreferredSize size{}; PreferredPosition position{}; };
struct GeometryState { GeometryBinding binding{}; };
struct Observer { GeometryState geometry{}; };
std::map<HWND,Observer> g_visibility{{1,{}},{2,{}}};
RECT main_area{}, child_area{}, main_frame{}, frame{};
UINT main_dpi=96, child_dpi=144;
HWND main_window=1;
std::vector<UINT> placements;
HWND MiniAppMainWindow() { return main_window; }
std::optional<RECT> MainWindowFrame() { return main_window ? std::optional<RECT>(main_frame) : std::nullopt; }
std::optional<MonitorPlacement> ReadMonitorPlacement(const GeometryBinding&) { return std::nullopt; }
std::optional<PreferredSize> ReadPreferredSize(const GeometryBinding&) { return std::nullopt; }
std::optional<PreferredPosition> ReadPreferredPosition(const GeometryBinding&) { return std::nullopt; }
HMONITOR FindMonitor(const std::wstring&) { return nullptr; }
HMONITOR MonitorFromWindow(HWND window,UINT) { return reinterpret_cast<HMONITOR>(window==1 ? 1 : 2); }
HMONITOR MonitorFromWindow(std::nullptr_t,UINT) { return reinterpret_cast<HMONITOR>(1); }
bool GetMonitorInfo(HMONITOR monitor,MONITORINFO* info) {
  info->rcWork=monitor==reinterpret_cast<HMONITOR>(1) ? main_area : child_area; return true;
}
bool GetWindowRect(HWND,RECT* rect) { *rect=frame; return true; }
UINT GetDpiForWindow(HWND window) { return window==1 ? main_dpi : child_dpi; }
int MulDiv(int value,UINT numerator,int denominator) {
  return static_cast<int>(std::lround(value*double(numerator)/denominator));
}
bool SetWindowPos(HWND,std::nullptr_t,LONG x,LONG y,LONG w,LONG h,UINT flags) {
  placements.push_back(flags);
  if (!(flags & SWP_NOSIZE)) frame={x,y,x+w,y+h};
  child_dpi=main_dpi;
  child_area=main_area;
  return true;
}
'''
        suffix = r'''
int main() {
  const RECT areas[]{{0,0,1920,1040}, {-2560,40,0,1440}, {100,-1200,3940,960}, {0,0,640,480}};
  for (const auto& area : areas) {
    for (UINT dpi : {96u, 144u, 192u}) {
      main_window=1; main_area=area; child_area={0,0,800,600};
      main_dpi=dpi; child_dpi=96;
      const LONG mw=std::min(area.right-area.left, MulDiv(960,dpi,96));
      const LONG mh=std::min(area.bottom-area.top, MulDiv(700,dpi,96));
      main_frame={area.left+20, area.top+15, area.left+20+mw, area.top+15+mh};
      const RECT visible{std::max(area.left,main_frame.left), std::max(area.top,main_frame.top),
                         std::min(area.right,main_frame.right), std::min(area.bottom,main_frame.bottom)};
      const LONG cap_w=visible.right-visible.left, cap_h=visible.bottom-visible.top;
      for (const char* kind : {"miniApp", "widget", "html"}) {
        g_visibility[2].geometry.binding={"@u:test", kind, 1};
        placements.clear();
        PlaceDefault(2);
        assert(placements.size()==2 && (placements[0]&SWP_NOSIZE) && !(placements[1]&SWP_NOSIZE));
        assert(frame.right-frame.left==cap_w && frame.bottom-frame.top==cap_h);
        assert(frame.left==visible.left && frame.top==visible.top);
        const SIZE min=MinimumWindowSize(2);
        assert(min.cx==std::min<LONG>(MulDiv(393,dpi,96), cap_w));
        assert(min.cy==std::min<LONG>(MulDiv(520,dpi,96), cap_h));
      }
      // Fallback без главного окна Лизы — 960×700 dp, ограниченный work area.
      main_window=0; child_area=area; child_dpi=dpi;
      g_visibility[2].geometry.binding={"@u:test", "html", 1};
      const RECT fallback=PresentationFrame(2);
      assert(fallback.right-fallback.left==std::min<LONG>(area.right-area.left, MulDiv(960,dpi,96)));
      assert(fallback.bottom-fallback.top==std::min<LONG>(area.bottom-area.top, MulDiv(700,dpi,96)));
    }
  }
}
'''
        self.compile_and_run(shutil.which('clang++') or shutil.which('g++'),
                             prefix + constants + functions + suffix, 'cpp',
                             ['-std=c++17', '-Wall', '-Wextra', '-Werror'])

    def test_macos_shared_default_frame_and_minimum_across_all_kinds(self):
        source = MACOS.read_text()
        self.assertNotIn('private static func defaultFrame(', source)
        self.assertNotIn('private static let minimumSize', source)
        helpers = source.split('// BEGIN MINIAPP WINDOW PREFERENCES', 1)[1]
        helpers = helpers.split('\n', 1)[1].split('// END MINIAPP WINDOW PREFERENCES', 1)[0]
        harness = 'import Cocoa\n' + helpers + r'''
for kind in ["miniApp", "widget", "html"] {
  let ctx = MiniAppGeometryContext(accountUserId: "@u:test", kind: kind, generation: 1)
  precondition(ctx.supportsSharedGeometry && ctx.preferenceAccount == "@u:test")
}
for rejected in ["", "unknown"] {
  let ctx = MiniAppGeometryContext(accountUserId: "@u:test", kind: rejected, generation: 1)
  precondition(!ctx.supportsSharedGeometry && ctx.preferenceAccount == nil)
}
for area in [NSRect(x: 0, y: 25, width: 1440, height: 875),
             NSRect(x: -2560, y: 40, width: 2560, height: 1400),
             NSRect(x: 0, y: 0, width: 320, height: 250)] {
  let main = NSRect(x: area.minX + 20, y: area.minY + 15,
                    width: min(960, area.width), height: min(700, area.height))
  let cap = MiniAppWindowGeometry.available(main: main, area: area)
  let frame = MiniAppWindowGeometry.frame(preferred: nil, main: main, area: area)
  precondition(frame.size == cap)
  precondition(area.contains(frame))
  let minSize = MiniAppWindowGeometry.minimum(main: main, area: area)
  precondition(minSize == NSSize(width: min(393, cap.width), height: min(520, cap.height)))
}
'''
        self.compile_and_run(shutil.which('swiftc'), harness, 'swift', [])


if __name__ == '__main__':
    unittest.main()
