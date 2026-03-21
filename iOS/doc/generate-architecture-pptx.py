#!/usr/bin/env nix-shell
#!nix-shell -i python3 -p "python3.withPackages(ps: [ps.python-pptx])"
# -*- coding: utf-8 -*-
"""
Reliable OMI Architecture — IR Slide Format
ウォームグレーキャンバス + チャコールカード (16px角丸)
図解中心・1枚1インサイト
"""

from pptx import Presentation
from pptx.util import Inches, Pt, Emu
from pptx.dml.color import RGBColor
from pptx.enum.text import PP_ALIGN, MSO_ANCHOR
from pptx.enum.shapes import MSO_SHAPE
import os

# ── IR Design Tokens ───────────────────────────────────────────
CANVAS      = RGBColor(0xC5, 0xC5, 0xC5)
CARD        = RGBColor(0x1E, 0x1E, 0x1E)
CARD_ALT    = RGBColor(0x2A, 0x2A, 0x2A)
CARD_STRIPE = RGBColor(0x2F, 0x2F, 0x2F)
TEXT_CANVAS = RGBColor(0x1E, 0x1E, 0x1E)
TEXT_CARD   = RGBColor(0xFF, 0xFF, 0xFF)
MUTED_CANVAS= RGBColor(0x5A, 0x5A, 0x5A)
MUTED_CARD  = RGBColor(0x8A, 0x8A, 0x8A)
WHITE       = RGBColor(0xFF, 0xFF, 0xFF)
TEAL        = RGBColor(0x2D, 0xD4, 0xBF)  # ダーク背景用の明るめティール
TEAL_DIM    = RGBColor(0x0D, 0x94, 0x88)

FONT_SANS = "Public Sans"
FONT_JP   = "Noto Sans JP"
FONT_MONO = "JetBrains Mono"

SLIDE_W = Inches(13.333)
SLIDE_H = Inches(7.5)
PAD     = Inches(0.67)    # 48px
GAP     = Inches(0.33)    # 24px
CARD_R  = 127000          # 16px in EMU (approx)

# ── shape color for "lines" in diagrams ────────────────────────
PIPE_REALTIME = RGBColor(0x2D, 0xD4, 0xBF)  # ティール = リアルタイム
PIPE_SYNC     = RGBColor(0xFF, 0xB8, 0x4D)  # アンバー = SD同期
PIPE_SHARED   = RGBColor(0xFF, 0xFF, 0xFF)   # 白 = 共有バス
PIPE_DIM      = RGBColor(0x5A, 0x5A, 0x5A)


# ── Helpers ────────────────────────────────────────────────────

def bg(slide, color):
    f = slide.background.fill
    f.solid()
    f.fore_color.rgb = color


def rect(slide, l, t, w, h, fill, line=None, radius=0):
    s = slide.shapes.add_shape(MSO_SHAPE.RECTANGLE, l, t, w, h)
    s.fill.solid()
    s.fill.fore_color.rgb = fill
    if line:
        s.line.color.rgb = line
        s.line.width = Pt(1.5)
    else:
        s.line.fill.background()
    if radius:
        s.adjustments[0] = radius  # does not work reliably; visual fallback
    return s


def card(slide, l, t, w, h, fill=CARD):
    return rect(slide, l, t, w, h, fill)


def txt(slide, l, t, w, h):
    tb = slide.shapes.add_textbox(l, t, w, h)
    tb.word_wrap = True
    tb.text_frame.word_wrap = True
    return tb


def p(tf, text, size, color=TEXT_CARD, font=FONT_JP, bold=False,
      align=PP_ALIGN.LEFT, sp_a=0, sp_b=0, weight=None):
    """Add paragraph. First call reuses empty default paragraph."""
    para = (tf.paragraphs[0]
            if len(tf.paragraphs) == 1 and tf.paragraphs[0].text == ""
            else tf.add_paragraph())
    para.text = text
    para.font.size = Pt(size)
    para.font.color.rgb = color
    para.font.name = font
    para.font.bold = bold
    para.alignment = align
    para.space_after = Pt(sp_a)
    para.space_before = Pt(sp_b)
    return para


def ap(tf, text, size, color=TEXT_CARD, font=FONT_JP, bold=False,
       align=PP_ALIGN.LEFT, sp_a=0, sp_b=0):
    """Always add new paragraph."""
    para = tf.add_paragraph()
    para.text = text
    para.font.size = Pt(size)
    para.font.color.rgb = color
    para.font.name = font
    para.font.bold = bold
    para.alignment = align
    para.space_after = Pt(sp_a)
    para.space_before = Pt(sp_b)
    return para


def label(slide, l, t, text, color=MUTED_CARD):
    """SECTION LABEL (mono uppercase)"""
    tb = txt(slide, l, t, Inches(3), Inches(0.3))
    p(tb.text_frame, text.upper(), 10, color, FONT_MONO)


def arrow_r(slide, l, t, w=Inches(0.5), h=Inches(0.18), color=PIPE_DIM):
    s = slide.shapes.add_shape(MSO_SHAPE.RIGHT_ARROW, l, t, w, h)
    s.fill.solid()
    s.fill.fore_color.rgb = color
    s.line.fill.background()
    return s


def arrow_d(slide, l, t, w=Inches(0.18), h=Inches(0.35), color=PIPE_DIM):
    s = slide.shapes.add_shape(MSO_SHAPE.DOWN_ARROW, l, t, w, h)
    s.fill.solid()
    s.fill.fore_color.rgb = color
    s.line.fill.background()
    return s


def dot(slide, l, t, size=Inches(0.18), fill=None, outline=TEXT_CARD):
    s = slide.shapes.add_shape(MSO_SHAPE.OVAL, l, t, size, size)
    if fill:
        s.fill.solid()
        s.fill.fore_color.rgb = fill
    else:
        s.fill.background()
    s.line.color.rgb = outline
    s.line.width = Pt(1.5)
    return s


def nav_dots(slide, total, active, y=Inches(6.8)):
    """ナビゲーションドット（右下）"""
    x_start = SLIDE_W - PAD - Inches(total * 0.35)
    for i in range(total):
        x = x_start + Inches(i * 0.35)
        dot(slide, x, y,
            fill=TEXT_CARD if i == active else None,
            outline=TEXT_CARD)


def badge(slide, l, t, text, dark=True):
    """バッジコンポーネント"""
    w = Inches(len(text) * 0.11 + 0.3)
    h = Inches(0.28)
    if dark:
        r = rect(slide, l, t, w, h, CARD)
        tb = txt(slide, l, t, w, h)
        p(tb.text_frame, text, 11, TEXT_CARD, FONT_MONO, align=PP_ALIGN.CENTER)
    else:
        r = rect(slide, l, t, w, h, RGBColor(0xAA, 0xAA, 0xAA))
        tb = txt(slide, l, t, w, h)
        p(tb.text_frame, text, 11, TEXT_CANVAS, FONT_MONO, align=PP_ALIGN.CENTER)
    return r


def diagram_box(slide, l, t, w, h, title, subtitle="", fill=CARD_ALT, title_color=TEXT_CARD, sub_color=MUTED_CARD, border=None):
    """ダイアグラム用ボックス（タイトル+サブ）"""
    rect(slide, l, t, w, h, fill, line=border)
    tb = txt(slide, l + Inches(0.12), t + Inches(0.08), w - Inches(0.24), h - Inches(0.16))
    tf = tb.text_frame
    tf.vertical_anchor = MSO_ANCHOR.MIDDLE
    p(tf, title, 13, title_color, FONT_JP, bold=False, align=PP_ALIGN.CENTER)
    if subtitle:
        ap(tf, subtitle, 10, sub_color, FONT_MONO, align=PP_ALIGN.CENTER)
    return tb


# ── Slides ─────────────────────────────────────────────────────

def s01_cover(prs):
    """表紙: ダークカード全面"""
    slide = prs.slides.add_slide(prs.slide_layouts[6])
    bg(slide, CANVAS)
    card(slide, PAD, PAD, SLIDE_W - PAD*2, SLIDE_H - PAD*2)

    # 大タイトル
    tb = txt(slide, Inches(1.2), Inches(1.5), Inches(10), Inches(3.0))
    tf = tb.text_frame
    p(tf, "Reliable OMI", 80, TEXT_CARD, FONT_SANS)
    ap(tf, "BLE データアーキテクチャ", 36, MUTED_CARD, FONT_JP, sp_b=16)
    ap(tf, "", 12, MUTED_CARD)
    ap(tf, "ウェアラブル音声デバイスからの", 20, MUTED_CARD, FONT_JP)
    ap(tf, "リアルタイムキャプチャとSDカード同期", 20, MUTED_CARD, FONT_JP)

    # バッジ
    badge(slide, Inches(1.2), Inches(5.8), "iOS")
    badge(slide, Inches(2.0), Inches(5.8), "BLE")
    badge(slide, Inches(2.9), Inches(5.8), "COMBINE")
    badge(slide, Inches(4.2), Inches(5.8), "OPUS")

    # フッター
    tb2 = txt(slide, Inches(1.2), Inches(6.5), Inches(5), Inches(0.3))
    p(tb2.text_frame, "Plural Reality  /  2026", 10, MUTED_CARD, FONT_MONO)

    nav_dots(slide, 8, 0)


def s02_big_picture(prs):
    """全体像: 1枚でデータの流れ全体を図解"""
    slide = prs.slides.add_slide(prs.slide_layouts[6])
    bg(slide, CANVAS)
    card(slide, PAD, PAD, SLIDE_W - PAD*2, SLIDE_H - PAD*2)

    label(slide, Inches(1.2), Inches(0.9), "architecture")

    # インサイト（タイトル）
    tb = txt(slide, Inches(1.2), Inches(1.2), Inches(10), Inches(0.6))
    p(tb.text_frame, "1つのイベントバスから、2つの独立したデータパスへ", 28, TEXT_CARD, FONT_JP)

    # ── Diagram ──
    # 上: OMIデバイス
    cx = Inches(5.8)  # 中央X
    diagram_box(slide, cx, Inches(2.1), Inches(2.0), Inches(0.7),
        "OMI デバイス", "Firmware / BLE", border=MUTED_CARD)

    # 矢印: デバイス → バス
    arrow_d(slide, cx + Inches(0.9), Inches(2.85), color=PIPE_SHARED)

    # 中央: イベントバス（横長・白枠）
    bus_w = Inches(8.0)
    bus_l = cx - Inches(3.0)
    bus_t = Inches(3.3)
    rect(slide, bus_l, bus_t, bus_w, Inches(0.65), CARD_ALT, line=TEXT_CARD)
    tb_bus = txt(slide, bus_l + Inches(0.3), bus_t + Inches(0.08), bus_w - Inches(0.6), Inches(0.5))
    tf_bus = tb_bus.text_frame
    tf_bus.vertical_anchor = MSO_ANCHOR.MIDDLE
    p(tf_bus, "BLEManager.valueChanges", 14, TEXT_CARD, FONT_MONO, align=PP_ALIGN.CENTER)
    ap(tf_bus, "全BLEデータが通過する単一の PassthroughSubject", 11, MUTED_CARD, FONT_JP, align=PP_ALIGN.CENTER)

    # ── 左パス: リアルタイム ──
    rt_x = Inches(1.8)
    arrow_d(slide, rt_x + Inches(1.2), Inches(4.0), color=PIPE_REALTIME)

    # パイプラインボックス
    rect(slide, rt_x, Inches(4.5), Inches(3.0), Inches(2.0), CARD_ALT, line=PIPE_REALTIME)
    tb_rt = txt(slide, rt_x + Inches(0.2), Inches(4.55), Inches(2.6), Inches(1.9))
    tf_rt = tb_rt.text_frame
    p(tf_rt, "リアルタイム音声", 16, TEAL, FONT_JP, sp_a=4)
    ap(tf_rt, "Combine パイプライン", 11, MUTED_CARD, FONT_MONO, sp_a=8)
    ap(tf_rt, "filter → parse → scan → collect", 10, MUTED_CARD, FONT_MONO, sp_a=2)
    ap(tf_rt, "", 6, MUTED_CARD)
    ap(tf_rt, "フラグメント再構成", 12, TEXT_CARD, FONT_JP, sp_a=2)
    ap(tf_rt, "Opusデコード", 12, TEXT_CARD, FONT_JP, sp_a=2)
    ap(tf_rt, "WAV書き込み", 12, TEXT_CARD, FONT_JP, sp_a=2)

    # ── 右パス: SD同期 ──
    sd_x = Inches(8.0)
    arrow_d(slide, sd_x + Inches(1.2), Inches(4.0), color=PIPE_SYNC)

    rect(slide, sd_x, Inches(4.5), Inches(3.0), Inches(2.0), CARD_ALT, line=PIPE_SYNC)
    tb_sd = txt(slide, sd_x + Inches(0.2), Inches(4.55), Inches(2.6), Inches(1.9))
    tf_sd = tb_sd.text_frame
    p(tf_sd, "SDカード同期", 16, PIPE_SYNC, FONT_JP, sp_a=4)
    ap(tf_sd, "純粋 Reducer", 11, MUTED_CARD, FONT_MONO, sp_a=8)
    ap(tf_sd, "reduceSyncPacket → Effects", 10, MUTED_CARD, FONT_MONO, sp_a=2)
    ap(tf_sd, "", 6, MUTED_CARD)
    ap(tf_sd, "TLVブロック解析", 12, TEXT_CARD, FONT_JP, sp_a=2)
    ap(tf_sd, "Opusデコード", 12, TEXT_CARD, FONT_JP, sp_a=2)
    ap(tf_sd, "WAV書き込み + 自動削除", 12, TEXT_CARD, FONT_JP, sp_a=2)

    # 中央のインサイト注記
    tb_note = txt(slide, Inches(5.0), Inches(4.7), Inches(2.8), Inches(1.6))
    tf_note = tb_note.text_frame
    p(tf_note, "設計意図", 11, MUTED_CARD, FONT_MONO, sp_a=6)
    ap(tf_note, "両パスは同じイベントバスを購読し、UUIDでフィルタ。互いに独立して動作。", 12, TEXT_CARD, FONT_JP)
    ap(tf_note, "", 6, MUTED_CARD)
    ap(tf_note, "接続が切れてもリアルタイムパイプラインの購読は生き続ける。", 12, TEAL, FONT_JP)

    nav_dots(slide, 8, 1)


def s03_realtime(prs):
    """リアルタイム: パイプラインの流れを視覚的に"""
    slide = prs.slides.add_slide(prs.slide_layouts[6])
    bg(slide, CANVAS)
    card(slide, PAD, PAD, SLIDE_W - PAD*2, SLIDE_H - PAD*2)

    label(slide, Inches(1.2), Inches(0.9), "real-time path")
    tb = txt(slide, Inches(1.2), Inches(1.2), Inches(10), Inches(0.6))
    p(tb.text_frame, "BLEパケットがWAVファイルになるまで", 28, TEXT_CARD, FONT_JP)

    # パイプライン図（横フロー）
    stages = [
        ("BLE通知",      PIPE_REALTIME, "19B10001"),
        ("ゲート",        PIPE_REALTIME, "切断時閉鎖"),
        ("ヘッダ解析",    PIPE_REALTIME, "3バイト"),
        ("scan蓄積",     PIPE_REALTIME, "フラグメント\n再構成"),
        ("バッチ",        PIPE_REALTIME, "×100"),
        ("WAV出力",      PIPE_REALTIME, "Opus→PCM"),
    ]

    n = len(stages)
    box_w = Inches(1.6)
    box_h = Inches(1.2)
    arrow_gap = Inches(0.45)
    total_w = box_w * n + arrow_gap * (n - 1)
    start_x = (SLIDE_W - total_w) / 2
    y = Inches(2.4)

    for i, (name, color, sub) in enumerate(stages):
        x = start_x + (box_w + arrow_gap) * i
        rect(slide, x, y, box_w, box_h, CARD_ALT, line=color)
        tb_s = txt(slide, x + Inches(0.1), y + Inches(0.1), box_w - Inches(0.2), box_h - Inches(0.2))
        tf_s = tb_s.text_frame
        tf_s.vertical_anchor = MSO_ANCHOR.MIDDLE
        p(tf_s, name, 14, TEXT_CARD, FONT_JP, align=PP_ALIGN.CENTER, sp_a=4)
        ap(tf_s, sub, 10, MUTED_CARD, FONT_MONO, align=PP_ALIGN.CENTER)
        if i < n - 1:
            arrow_r(slide, x + box_w + Inches(0.05), y + box_h/2 - Inches(0.09),
                    w=arrow_gap - Inches(0.1), color=color)

    # 下部: 2つのインサイトカード
    insight_y = Inches(4.2)
    iw = Inches(5.3)

    # 左: scan の意味
    rect(slide, Inches(1.2), insight_y, iw, Inches(2.2), CARD_ALT)
    tb_i1 = txt(slide, Inches(1.4), insight_y + Inches(0.15), iw - Inches(0.4), Inches(2.0))
    tf_i1 = tb_i1.text_frame
    p(tf_i1, "なぜ scan なのか", 16, TEAL, FONT_JP, sp_a=8)
    ap(tf_i1, "BLEパケットは1つのOpusフレームを複数に分割して送信する。", 13, TEXT_CARD, sp_a=4)
    ap(tf_i1, "scan 演算子でフラグメントを状態付きで蓄積し、", 13, TEXT_CARD, sp_a=2)
    ap(tf_i1, "index==0 が来た瞬間に前のフレームを完成として出力。", 13, TEXT_CARD, sp_a=2)
    ap(tf_i1, "", 6, MUTED_CARD)
    ap(tf_i1, "FrameAccumulator: 純粋な値型", 11, MUTED_CARD, FONT_MONO, sp_a=2)
    ap(tf_i1, "{ counter, inProgress, emitted }", 11, MUTED_CARD, FONT_MONO)

    # 右: Gate Pattern
    rect(slide, Inches(7.0), insight_y, iw, Inches(2.2), CARD_ALT)
    tb_i2 = txt(slide, Inches(7.2), insight_y + Inches(0.15), iw - Inches(0.4), Inches(2.0))
    tf_i2 = tb_i2.text_frame
    p(tf_i2, "なぜゲートなのか", 16, TEAL, FONT_JP, sp_a=8)
    ap(tf_i2, "BLEが切れるたびにパイプラインを破棄・再構築するのは無駄。", 13, TEXT_CARD, sp_a=4)
    ap(tf_i2, "CurrentValueSubject<Bool> をゲートにすることで、", 13, TEXT_CARD, sp_a=2)
    ap(tf_i2, "購読は生存したまま、パケットだけを遮断/通過させる。", 13, TEXT_CARD, sp_a=2)
    ap(tf_i2, "", 6, MUTED_CARD)
    ap(tf_i2, "suspend() → 閉 / resume() → 開", 11, MUTED_CARD, FONT_MONO, sp_a=2)
    ap(tf_i2, "再接続後は即座にデータが流れ始める", 11, TEAL, FONT_MONO)

    nav_dots(slide, 8, 2)


def s04_sd_sync(prs):
    """SD同期: Functional Core / Imperative Shell を図解"""
    slide = prs.slides.add_slide(prs.slide_layouts[6])
    bg(slide, CANVAS)
    card(slide, PAD, PAD, SLIDE_W - PAD*2, SLIDE_H - PAD*2)

    label(slide, Inches(1.2), Inches(0.9), "sd card sync")
    tb = txt(slide, Inches(1.2), Inches(1.2), Inches(10), Inches(0.6))
    p(tb.text_frame, "純粋Reducerで副作用を境界に追い出す", 28, TEXT_CARD, FONT_JP)

    # ── 大きな図: 外殻(Imperative Shell) + 内核(Functional Core) ──

    # 外殻（大きいボックス）
    shell_l = Inches(1.5)
    shell_t = Inches(2.2)
    shell_w = Inches(10.3)
    shell_h = Inches(4.2)
    rect(slide, shell_l, shell_t, shell_w, shell_h, CARD_ALT, line=PIPE_SYNC)

    tb_shell = txt(slide, shell_l + Inches(0.2), shell_t + Inches(0.08), Inches(3), Inches(0.3))
    p(tb_shell.text_frame, "IMPERATIVE SHELL", 10, PIPE_SYNC, FONT_MONO)

    # 内核（中央のボックス）
    core_l = Inches(3.8)
    core_t = Inches(2.8)
    core_w = Inches(5.7)
    core_h = Inches(2.0)
    rect(slide, core_l, core_t, core_w, core_h, CARD, line=TEAL)

    tb_core_label = txt(slide, core_l + Inches(0.2), core_t + Inches(0.08), Inches(3), Inches(0.3))
    p(tb_core_label.text_frame, "FUNCTIONAL CORE", 10, TEAL, FONT_MONO)

    # Core 内テキスト
    tb_core = txt(slide, core_l + Inches(0.3), core_t + Inches(0.45), core_w - Inches(0.6), core_h - Inches(0.6))
    tf_core = tb_core.text_frame
    p(tf_core, "reduceSyncPacket: (SyncAccumulator, Data) → SyncAccumulator", 12, TEXT_CARD, FONT_MONO, sp_a=8)
    ap(tf_core, "440B → TLVパース → Opusフレーム抽出 → 蓄積", 12, TEXT_CARD, FONT_JP, sp_a=4)
    ap(tf_core, "副作用なし。入力と出力だけ。テスト容易。", 12, TEAL, FONT_JP, sp_a=8)
    ap(tf_core, "出力: SyncEffect  (.flush | .sendHeartbeat | .transferComplete | .terminal)", 11, MUTED_CARD, FONT_MONO)

    # 左の入力矢印群
    inputs = [
        ("BLEデータ", "440B TLVブロック"),
        ("制御応答",   "1B ACKコード"),
    ]
    for i, (name, sub) in enumerate(inputs):
        iy = Inches(3.0) + Inches(i * 0.9)
        diagram_box(slide, Inches(1.7), iy, Inches(1.8), Inches(0.7), name, sub)
        arrow_r(slide, Inches(3.55), iy + Inches(0.25), w=Inches(0.2), color=PIPE_SHARED)

    # 右の出力: Effects
    effects = [
        (".flush",       "WAV書き込み"),
        (".heartbeat",   "80ブロック毎"),
        (".complete",    "DELETE + 完了"),
    ]
    for i, (name, sub) in enumerate(effects):
        ey = Inches(2.9) + Inches(i * 0.7)
        arrow_r(slide, Inches(9.55), ey + Inches(0.2), w=Inches(0.2), color=PIPE_SYNC)
        diagram_box(slide, Inches(9.85), ey, Inches(1.7), Inches(0.6), name, sub,
                    fill=CARD_STRIPE, border=PIPE_SYNC)

    # 下部インサイト
    tb_insight = txt(slide, Inches(1.7), Inches(5.2), Inches(9.5), Inches(1.0))
    tf_ins = tb_insight.text_frame
    p(tf_ins, "なぜこの構造か", 14, PIPE_SYNC, FONT_JP, sp_a=4)
    ap(tf_ins, "純粋関数は入出力だけでテストできる。BLE通信やファイルI/Oをモックせずにロジックを検証可能。", 13, TEXT_CARD, FONT_JP, sp_a=2)
    ap(tf_ins, "executeEffects() が唯一の副作用境界 — ここだけが「世界を変える」。", 13, TEXT_CARD, FONT_JP)

    nav_dots(slide, 8, 3)


def s05_connection(prs):
    """接続ライフサイクル: 状態遷移図"""
    slide = prs.slides.add_slide(prs.slide_layouts[6])
    bg(slide, CANVAS)
    card(slide, PAD, PAD, SLIDE_W - PAD*2, SLIDE_H - PAD*2)

    label(slide, Inches(1.2), Inches(0.9), "connection lifecycle")
    tb = txt(slide, Inches(1.2), Inches(1.2), Inches(10), Inches(0.6))
    p(tb.text_frame, ".linked が全サービス発見を保証する", 28, TEXT_CARD, FONT_JP)

    # ── 状態遷移図（横フロー）──
    states = [
        ("off",          False, "電源オフ"),
        ("on",           False, "BT有効"),
        ("connecting",   False, "接続中"),
        ("connected",    False, "接続済"),
        ("linked",       True,  "全発見完了"),
    ]
    n = len(states)
    box_w = Inches(1.8)
    box_h = Inches(0.9)
    arrow_gap = Inches(0.4)
    total_w = box_w * n + arrow_gap * (n - 1)
    start_x = (SLIDE_W - total_w) / 2
    y = Inches(2.3)

    for i, (name, is_key, desc) in enumerate(states):
        x = start_x + (box_w + arrow_gap) * i
        border_c = TEAL if is_key else MUTED_CARD
        rect(slide, x, y, box_w, box_h, CARD_ALT if not is_key else CARD, line=border_c)
        tb_s = txt(slide, x + Inches(0.05), y + Inches(0.08), box_w - Inches(0.1), box_h - Inches(0.16))
        tf_s = tb_s.text_frame
        tf_s.vertical_anchor = MSO_ANCHOR.MIDDLE
        p(tf_s, f".{name}", 14, TEAL if is_key else TEXT_CARD, FONT_MONO, align=PP_ALIGN.CENTER, sp_a=2)
        ap(tf_s, desc, 10, MUTED_CARD, FONT_JP, align=PP_ALIGN.CENTER)
        if i < n - 1:
            arrow_r(slide, x + box_w + Inches(0.03), y + box_h/2 - Inches(0.09),
                    w=arrow_gap - Inches(0.06), color=MUTED_CARD)

    # disconnected を下に配置（ループ矢印の代わり）
    dc_x = start_x + (box_w + arrow_gap) * 2  # connecting の下あたり
    dc_y = Inches(3.7)
    rect(slide, dc_x, dc_y, Inches(2.2), Inches(0.7), CARD_ALT, line=RGBColor(0xFF, 0x6B, 0x6B))
    tb_dc = txt(slide, dc_x + Inches(0.05), dc_y + Inches(0.05), Inches(2.1), Inches(0.6))
    tf_dc = tb_dc.text_frame
    tf_dc.vertical_anchor = MSO_ANCHOR.MIDDLE
    p(tf_dc, ".disconnected", 13, RGBColor(0xFF, 0x6B, 0x6B), FONT_MONO, align=PP_ALIGN.CENTER, sp_a=2)
    ap(tf_dc, "即座に再接続を試行", 10, MUTED_CARD, FONT_JP, align=PP_ALIGN.CENTER)

    # .linked から下への注記
    linked_x = start_x + (box_w + arrow_gap) * 4
    arrow_d(slide, linked_x + Inches(0.8), y + box_h + Inches(0.05), color=TEAL)

    # 「ここで何が起きるか」
    tb_what = txt(slide, Inches(1.2), Inches(4.7), Inches(10.8), Inches(1.7))
    tf_what = tb_what.text_frame
    p(tf_what, ".linked 到達時の連鎖", 16, TEAL, FONT_JP, sp_a=8)
    ap(tf_what, "ContentView.onChange(.linked) — 単一のディスパッチポイント", 13, TEXT_CARD, FONT_JP, sp_a=4)
    ap(tf_what, "", 4, MUTED_CARD)
    ap(tf_what, "1. recordingManager.handleReconnect → パイプラインのゲートを開く + 音声通知を有効化", 13, TEXT_CARD, FONT_JP, sp_a=2)
    ap(tf_what, "2. storageSyncManager.handleReconnect → codec + storageInfo が揃い次第、自動同期開始", 13, TEXT_CARD, FONT_JP, sp_a=2)
    ap(tf_what, "", 4, MUTED_CARD)
    ap(tf_what, "全サービス・全Characteristicの発見完了後にのみ .linked に遷移。", 12, MUTED_CARD, FONT_JP, sp_a=2)
    ap(tf_what, "pendingServiceDiscovery カウンタがゼロになるまで遷移しない → 不完全な状態でのアクセスを防止。", 12, MUTED_CARD, FONT_JP)

    nav_dots(slide, 8, 4)


def s06_codec(prs):
    """コーデック: 3種の統一インターフェース"""
    slide = prs.slides.add_slide(prs.slide_layouts[6])
    bg(slide, CANVAS)
    card(slide, PAD, PAD, SLIDE_W - PAD*2, SLIDE_H - PAD*2)

    label(slide, Inches(1.2), Inches(0.9), "codecs")
    tb = txt(slide, Inches(1.2), Inches(1.2), Inches(10), Inches(0.6))
    p(tb.text_frame, "3種のコーデック、1つのプロトコル", 28, TEXT_CARD, FONT_JP)

    # 中央: protocol Codec ボックス
    proto_w = Inches(4.0)
    proto_l = (SLIDE_W - proto_w) / 2
    proto_t = Inches(2.2)
    rect(slide, proto_l, proto_t, proto_w, Inches(0.8), CARD, line=TEAL)
    tb_proto = txt(slide, proto_l + Inches(0.2), proto_t + Inches(0.1), proto_w - Inches(0.4), Inches(0.6))
    tf_proto = tb_proto.text_frame
    tf_proto.vertical_anchor = MSO_ANCHOR.MIDDLE
    p(tf_proto, "protocol Codec", 16, TEAL, FONT_MONO, align=PP_ALIGN.CENTER, sp_a=2)
    ap(tf_proto, "decode(Data) → Data    pcmBuffer(Data) → PCMBuffer", 10, MUTED_CARD, FONT_MONO, align=PP_ALIGN.CENTER)

    # 3本の矢印が下に分岐
    arrow_d(slide, Inches(3.5), Inches(3.05), color=MUTED_CARD)
    arrow_d(slide, Inches(6.5), Inches(3.05), color=MUTED_CARD)
    arrow_d(slide, Inches(9.5), Inches(3.05), color=MUTED_CARD)

    # 3つのコーデックカード
    codecs = [
        ("OpusCodec",  TEAL, [
            "Opusライブラリでデコード",
            "opusPCMFormat: .int16",
            "FW ID: 20 (8kHz), 21 (16kHz)",
            "",
            "最も一般的なコーデック",
        ]),
        ("µLawCodec", PIPE_SYNC, [
            "256エントリの変換テーブル",
            "muLawToLinearTable → Int16",
            "FW ID: 10 (8kHz), 11 (16kHz)",
            "",
            "電話品質の圧縮",
        ]),
        ("PcmCodec", MUTED_CARD, [
            "パススルー（無変換）",
            "入力データをそのまま返す",
            "FW ID: 0 (8kHz), 1 (16kHz)",
            "",
            "非圧縮生音声",
        ]),
    ]

    cw = Inches(3.2)
    cgap = (Inches(10.3) - cw * 3) / 2
    for i, (name, color, lines) in enumerate(codecs):
        x = Inches(1.5) + (cw + cgap) * i
        y = Inches(3.6)
        rect(slide, x, y, cw, Inches(2.2), CARD_ALT, line=color)
        tb_c = txt(slide, x + Inches(0.2), y + Inches(0.15), cw - Inches(0.4), Inches(2.0))
        tf_c = tb_c.text_frame
        p(tf_c, name, 16, color, FONT_MONO, sp_a=6)
        for line in lines:
            if line == "":
                ap(tf_c, "", 4, MUTED_CARD)
            else:
                ap(tf_c, line, 11, TEXT_CARD if not line.startswith("FW") else MUTED_CARD,
                   FONT_JP if not line.startswith("FW") else FONT_MONO, sp_a=2)

    # 出力
    tb_out = txt(slide, Inches(1.5), Inches(6.1), Inches(10), Inches(0.5))
    tf_out = tb_out.text_frame
    p(tf_out, "全コーデック共通出力: 16bit符号付きPCM / モノラル / 非インターリーブ → AVAudioFile → .wav", 12, MUTED_CARD, FONT_JP, align=PP_ALIGN.CENTER)

    nav_dots(slide, 8, 5)


def s07_patterns(prs):
    """設計パターン一覧: ハイライトリスト"""
    slide = prs.slides.add_slide(prs.slide_layouts[6])
    bg(slide, CANVAS)
    card(slide, PAD, PAD, SLIDE_W - PAD*2, SLIDE_H - PAD*2)

    label(slide, Inches(1.2), Inches(0.9), "design patterns")
    tb = txt(slide, Inches(1.2), Inches(1.2), Inches(10), Inches(0.6))
    p(tb.text_frame, "このコードベースを貫く6つの設計判断", 28, TEXT_CARD, FONT_JP)

    patterns = [
        ("Functional Core / Imperative Shell",
         "純粋Reducerで同期ロジックを記述し、副作用をexecuteEffects()の一点に集中"),
        ("共有イベントバス",
         "全BLEデータが1つのPassthroughSubjectを通過 → 購読者はUUIDフィルタだけで独立動作"),
        ("Gate Pattern",
         "CurrentValueSubject<Bool>で通過/遮断を切り替え → パイプラインを壊さずBLE切断に耐える"),
        ("Pipeline = State",
         "RecordingPipelineの存在自体が「録音中」を意味する → 個別フラグ不要"),
        ("アトミック状態統合",
         "Friend.storageInfoが旧3つの@Published値を1つに統合 → CombineLatestのタイミング問題を排除"),
        ("バックグラウンド維持",
         "無音バッファのループ再生でiOSのオーディオバックグラウンドモードを活用しプロセス生存"),
    ]

    list_l = Inches(1.5)
    list_w = Inches(10.3)
    item_h = Inches(0.62)
    gap = Inches(0.04)
    y_start = Inches(2.2)

    for i, (title, desc) in enumerate(patterns):
        y = y_start + (item_h + gap) * i
        fill = CARD_STRIPE if i % 2 == 0 else CARD_ALT
        rect(slide, list_l, y, list_w, item_h, fill)

        # 番号
        tb_n = txt(slide, list_l + Inches(0.15), y + Inches(0.05), Inches(0.4), item_h - Inches(0.1))
        p_n = p(tb_n.text_frame, str(i + 1), 14, MUTED_CARD, FONT_MONO)

        # タイトル
        tb_t = txt(slide, list_l + Inches(0.55), y + Inches(0.05), Inches(3.8), item_h - Inches(0.1))
        tf_t = tb_t.text_frame
        tf_t.vertical_anchor = MSO_ANCHOR.MIDDLE
        p(tf_t, title, 13, TEXT_CARD, FONT_JP)

        # 矢印
        tb_a = txt(slide, list_l + Inches(4.4), y + Inches(0.05), Inches(0.3), item_h - Inches(0.1))
        tf_a = tb_a.text_frame
        tf_a.vertical_anchor = MSO_ANCHOR.MIDDLE
        p(tf_a, "→", 12, MUTED_CARD, FONT_MONO, align=PP_ALIGN.CENTER)

        # 説明
        tb_d = txt(slide, list_l + Inches(4.8), y + Inches(0.05), Inches(5.3), item_h - Inches(0.1))
        tf_d = tb_d.text_frame
        tf_d.vertical_anchor = MSO_ANCHOR.MIDDLE
        p(tf_d, desc, 12, MUTED_CARD, FONT_JP)

    nav_dots(slide, 8, 6)


def s08_end(prs):
    """エンド: ダークカード全面"""
    slide = prs.slides.add_slide(prs.slide_layouts[6])
    bg(slide, CANVAS)
    card(slide, PAD, PAD, SLIDE_W - PAD*2, SLIDE_H - PAD*2)

    tb = txt(slide, Inches(2), Inches(2.5), Inches(9), Inches(2.5))
    tf = tb.text_frame
    p(tf, "Reliable OMI", 80, TEXT_CARD, FONT_SANS, align=PP_ALIGN.CENTER)
    ap(tf, "plural-reality/reliable-omi", 16, MUTED_CARD, FONT_MONO, align=PP_ALIGN.CENTER, sp_b=24)

    # バッジ群（中央）
    badges_data = ["COREBLUETOOTH", "COMBINE", "OPUS", "FUNCTIONAL CORE"]
    total_badge_w = sum(len(b) * 0.095 + 0.3 for b in badges_data) + 0.1 * (len(badges_data) - 1)
    bx = (13.333 - total_badge_w) / 2
    for b in badges_data:
        bw = len(b) * 0.095 + 0.3
        badge(slide, Inches(bx), Inches(5.3), b)
        bx += bw + 0.12

    nav_dots(slide, 8, 7)


# ── Main ───────────────────────────────────────────────────────

def main():
    prs = Presentation()
    prs.slide_width = SLIDE_W
    prs.slide_height = SLIDE_H

    s01_cover(prs)
    s02_big_picture(prs)
    s03_realtime(prs)
    s04_sd_sync(prs)
    s05_connection(prs)
    s06_codec(prs)
    s07_patterns(prs)
    s08_end(prs)

    out = os.path.join(os.path.dirname(os.path.abspath(__file__)),
                       "reliable-omi-architecture.pptx")
    prs.save(out)
    print(f"Generated: {out}")
    print(f"Slides: {len(prs.slides)}")


main()
