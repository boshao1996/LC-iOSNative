#!/usr/bin/env python3
"""悬浮球/宠物动作状态机回归检查（静态不变量，构建前跑）。

覆盖：单击竖列、双击切换卡、长按关全部、拖动吸附、
闲置隐藏摸屏唤回、停靠（露半/完全隐藏）点击与长按探头反馈、
宠物动画帧调度。任一不变量被改掉即失败，防状态机回归。
"""
import pathlib
import re
import sys

src = pathlib.Path("Sources/LCNPFloatingBall.m").read_text()
checks = [
    ("长按延迟 0.5 秒", r"LCNPFloatingButtonLongPressDelay = 0\.5"),
    ("单击展开/收起竖列", r"performSingleTap[\s\S]{0,300}expandDock"),
    ("双击只开切换卡", r"performDoubleTap[\s\S]{0,300}presentAppSwitcher"),
    ("长按关全部", r"performLongPress[\s\S]{0,1200}closeAllGuestsAndReturnDesktop"),
    ("长按始终探头", r"performLongPress[\s\S]{0,400}wakeFromIdleHidden"),
    ("拖动吸附四边", r"endPanCancelled[\s\S]{0,1800}saveBallPosition"),
    ("摸屏唤回", r"noteScreenTouchBegan[\s\S]{0,400}wakeFromIdleHidden"),
    ("隐藏态球位触摸直达", r"ballIdleHidden"),
    ("停靠触摸探头反馈", r"ballTouchesBegan[\s\S]{0,900}ballActionFeedback"),
    ("宠物帧调度", r"schedulePetFrame[\s\S]{0,600}petFrameIndex"),
    ("唤回重启宠物帧", r"wakeFromIdleHidden[\s\S]{0,700}schedulePetFrame"),
]
failed = [name for name, pat in checks if not re.search(pat, src)]
for name, _ in checks:
    print(("FAIL " if name in failed else "ok   ") + name)
sys.exit(1 if failed else 0)
