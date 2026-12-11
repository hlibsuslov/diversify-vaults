"""Renders the README diagrams into docs/media/<name>.svg and docs/media/<name>-dark.svg.

Run:  python3 scripts/diagrams.py   (or py -3 on Windows)

The style is the one of the "How it works" picture in the diversify README (scripts/diagram.py there): the same canvas
width, fonts, colours, cards, icons and arrows, so the two READMEs read as one series. The pictures carry only short
labels; the README explains every number in text. Output is deterministic: running the script twice gives the same
bytes, and CI checks that docs/media/ matches it.
"""
import math
from pathlib import Path

W = 1260
GRID = 10  # heights are rounded up to this grid
FONT = "Inter, ui-sans-serif, system-ui, -apple-system, 'Segoe UI', Roboto, Helvetica, Arial, sans-serif"

# Colours match GitHub's light and dark page backgrounds so the image blends in.
THEMES = {
    "": dict(bg="#FFFFFF", card="#F6F8FA", edge="#D0D7DE", ink="#1F2328", mute="#59636E", accent="#1D4ED8"),
    "-dark": dict(bg="#0D1117", card="#161B22", edge="#30363D", ink="#E6EDF3", mute="#9198A1", accent="#4C8DFF"),
}

CW, CH, M, GAP = 356, 220, 30, 66  # card size, outer margin, gap between cards
COLS = [M + i * (CW + GAP) for i in range(3)]
PAD = 12  # space between a card and an arrow end


def esc(s: str) -> str:
    return s.replace("&", "&amp;").replace("<", "&lt;").replace(">", "&gt;")


def num(v: float) -> str:
    """Stable number formatting: integers without a decimal point, the rest with one decimal."""
    return str(int(v)) if float(v).is_integer() else f"{v:.1f}"


# --------------------------------------------------------------------------------------------------------------------
# Icons: lines on a ~56 px grid centred at (cx, cy), 3 px stroke with round ends; fills only for small accents.
# --------------------------------------------------------------------------------------------------------------------


def gear() -> str:
    teeth, ro, ri = 8, 24, 18
    pts = []
    for i in range(teeth * 4):
        a = math.pi * 2 * i / (teeth * 4)
        r = ro if i % 4 in (1, 2) else ri
        pts.append(f"{r * math.cos(a):.1f} {r * math.sin(a):.1f}")
    return f'<path d="M{" L".join(pts)} Z"/><circle r="7"/>'


def icon(kind: str, cx: float, cy: float, c: str, scale: float = 1) -> str:
    size = f" scale({scale})" if scale != 1 else ""
    g = f'<g transform="translate({num(cx)} {num(cy)}){size}" fill="none" stroke="{c}" stroke-width="3" stroke-linecap="round" stroke-linejoin="round">'
    dot = lambda x, y, r=3: f'<circle cx="{x}" cy="{y}" r="{r}" fill="{c}" stroke="none"/>'
    # Taken from diversify's scripts/diagram.py.
    if kind == "deposit":
        body = '<path d="M0 -26 V6 M-11 -5 L0 6 L11 -5"/><path d="M-24 2 V20 H24 V2"/>'
    elif kind == "address":
        sq = lambda x, y: f'<rect x="{x}" y="{y}" width="16" height="16" rx="3"/><rect x="{x + 6}" y="{y + 6}" width="4" height="4" fill="{c}" stroke="none"/>'
        dots = "".join(f'<rect x="{x}" y="{y}" width="5" height="5" fill="{c}" stroke="none"/>' for x, y in ((6, 6), (16, 12), (8, 18), (19, 21)))
        body = sq(-24, -24) + sq(8, -24) + sq(-24, 8) + dots
    elif kind in ("engine", "operator"):
        body = gear()
    elif kind == "dex":
        body = '<path d="M-22 -9 H20 M12 -17 L20 -9 L12 -1"/><path d="M22 9 H-20 M-12 1 L-20 9 L-12 17"/>'
    elif kind == "basket":
        ends = [(0, -23), (23 * math.cos(math.radians(40)), 23 * math.sin(math.radians(40))),
                (-23 * math.cos(math.radians(20)), 23 * math.sin(math.radians(20)))]
        spokes = "".join(f'<path d="M0 0 L{x:.1f} {y:.1f}"/>' for x, y in ends)
        body = f'<path d="M0 0 L0 -23 A23 23 0 0 1 {ends[1][0]:.1f} {ends[1][1]:.1f} Z" fill="{c}" fill-opacity="0.22" stroke="none"/><circle r="23"/>' + spokes
    elif kind == "wallet":
        body = '<rect x="-25" y="-17" width="50" height="36" rx="6"/><path d="M-19 -17 L12 -26 L15 -17"/><rect x="8" y="-4" width="17" height="11" rx="3"/>'
    # New for this repository.
    elif kind == "owner":  # a key
        body = '<circle cx="-12" cy="0" r="11"/><path d="M-1 0 H25 M17 0 V9 M24 0 V7"/>' + dot(-12, 0)
    elif kind == "factory":  # saw-tooth roof, chimney, windows
        windows = "".join(f'<rect x="{x}" y="10" width="6" height="6" fill="{c}" stroke="none"/>' for x in (-18, -4, 10))
        body = '<path d="M-25 23 V-4 L-11 5 V-4 L3 5 V-4 L17 5 V-24 H25 V23 Z"/>' + windows
    elif kind == "vault":  # a safe: body, dial, handle, feet
        body = ('<rect x="-25" y="-22" width="50" height="40" rx="6"/><circle cx="-4" cy="-2" r="9"/>'
                '<path d="M-4 -2 L2 -8 M15 -10 V6 M-17 18 V24 M17 18 V24"/>') + dot(-4, -2, 2)
    elif kind == "guardian":  # a shield
        body = '<path d="M0 -26 L22 -18 V-1 C22 13 13 22 0 27 C-13 22 -22 13 -22 -1 V-18 Z"/><path d="M0 -14 V14"/>'
    elif kind == "policy":  # a list with check marks
        rows = "".join(f'<path d="M-24 {y} L-19 {y + 5} L-11 {y - 5}"/><path d="M-1 {y} H24"/>' for y in (-16, 0, 16))
        body = rows
    elif kind == "pool":  # two overlapping drops of liquidity
        body = ('<path d="M0 -13.2 A16 16 0 0 1 0 13.2 A16 16 0 0 1 0 -13.2 Z" fill="' + c + '" fill-opacity="0.22" stroke="none"/>'
                '<circle cx="-9" cy="0" r="16"/><circle cx="9" cy="0" r="16"/>')
    elif kind == "pause":
        body = '<rect x="-15" y="-21" width="10" height="42" rx="3"/><rect x="5" y="-21" width="10" height="42" rx="3"/>'
    elif kind == "stop":  # a circle with a slash
        body = '<circle r="21"/><path d="M-15 -15 L15 15"/>'
    else:
        raise ValueError(kind)
    return g + body + "</g>"


# --------------------------------------------------------------------------------------------------------------------
# Building blocks, values as in diversify's scripts/diagram.py.
# --------------------------------------------------------------------------------------------------------------------


def card(i, kind, label, sub, x, y, t, highlight=False, h=CH):
    cx = x + CW / 2
    edge, width = (t["accent"], 2.5) if highlight else (t["edge"], 2)
    out = [f'<rect x="{num(x)}" y="{num(y)}" width="{CW}" height="{h}" rx="18" fill="{t["card"]}" stroke="{edge}" stroke-width="{width}"/>']
    if i is not None:
        out += [f'<circle cx="{num(x + 30)}" cy="{num(y + 30)}" r="15" fill="{t["accent"]}"/>',
                f'<text x="{num(x + 30)}" y="{num(y + 36)}" text-anchor="middle" font-size="17" font-weight="700" fill="{t["bg"]}">{i}</text>']
    out += [icon(kind, cx, y + 68, t["accent"]),
            f'<text x="{num(cx)}" y="{num(y + 152)}" text-anchor="middle" font-size="35" font-weight="600" fill="{t["ink"]}">{esc(label)}</text>']
    if sub:
        out.append(f'<text x="{num(cx)}" y="{num(y + 190)}" text-anchor="middle" font-size="21" fill="{t["mute"]}">{esc(sub)}</text>')
    return out


def arrow(x1, y1, x2, y2, t, colour="accent", width=3.5, dash=""):
    return line([(x1, y1), (x2, y2)], t, colour, width, dash)


def line(points, t, colour="accent", width=3.5, dash="", head=True):
    """A polyline (straight segments) ending in an arrow head."""
    d = f' stroke-dasharray="{dash}"' if dash else ""
    path = "M" + " L".join(f"{num(x)} {num(y)}" for x, y in points)
    end = f' marker-end="url(#head-{colour})"' if head else ""
    return f'<path d="{path}" fill="none" stroke="{t[colour]}" stroke-width="{width}" stroke-linecap="round" stroke-linejoin="round"{d}{end}/>'


def pill_width(text: str) -> float:
    return 14 + len(text) * 10.6


def pill(cx, cy, text, t, dash="", min_width=0):
    w, h = max(pill_width(text), min_width), 40
    d = f' stroke-dasharray="{dash}"' if dash else ""
    return [f'<rect x="{cx - w / 2:.1f}" y="{num(cy - h / 2)}" width="{w:.1f}" height="{h}" rx="20" fill="{t["bg"]}" stroke="{t["mute"]}" stroke-width="2"{d}/>',
            f'<text x="{num(cx)}" y="{num(cy + 7)}" text-anchor="middle" font-size="20" font-weight="500" fill="{t["ink"]}">{esc(text)}</text>']


def caption(cx, y, text, t, colour="mute", weight=400, anchor="middle", size=19):
    return f'<text x="{num(cx)}" y="{num(y)}" text-anchor="{anchor}" font-size="{size}" font-weight="{weight}" fill="{t[colour]}">{esc(text)}</text>'


def svg(t, height, body, title):
    marker = lambda c: (f'<marker id="head-{c}" viewBox="0 0 10 10" refX="8" refY="5" markerWidth="4.5" markerHeight="4.5" orient="auto">'
                        f'<path d="M0 0 L10 5 L0 10 z" fill="{t[c]}"/></marker>')
    h = math.ceil(height / GRID) * GRID
    head = [f'<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 {W} {h}" width="{W}" height="{h}" font-family="{FONT}" role="img">',
            f"<title>{esc(title)}</title>",
            f'<defs>{marker("accent")}{marker("mute")}</defs>',
            f'<rect width="{W}" height="{h}" fill="{t["bg"]}"/>']
    return "\n".join(head + body + ["</svg>"]) + "\n"


# --------------------------------------------------------------------------------------------------------------------
# 1. How the vault works
# --------------------------------------------------------------------------------------------------------------------


def how_it_works(t):
    r0, r1 = 100, 490
    s = []
    s += card(1, "owner", "Your wallet", "owner · sets the rules", COLS[0], r0, t)
    s += card(2, "factory", "Factory", "CREATE2 · EIP-1167 clone", COLS[1], r0, t)
    s += card(3, "vault", "Your vault", "your funds · on-chain policy", COLS[2], r0, t, highlight=True)
    s += card(4, "dex", "DEX swap", "allowed pools · TWAP floor", COLS[2], r1, t)
    s += card(5, "wallet", "Destination", "you or an address you allowed", COLS[0], r1, t)

    mid0 = r0 + CH / 2
    gap01 = COLS[0] + CW + GAP / 2
    s.append(arrow(COLS[0] + CW + PAD, mid0, COLS[1] - PAD, mid0, t))
    s.append(caption(gap01, mid0 - 14, "create", t, "accent", 600))
    s.append(arrow(COLS[1] + CW + PAD, mid0, COLS[2] - PAD, mid0, t))

    # Vault <-> DEX: the operator's signed swap goes down; the bought tokens come back up into the vault.
    c = COLS[2] + CW / 2
    top, bottom = r0 + CH + PAD, r1 - PAD
    s.append(arrow(c + 110, top, c + 110, bottom, t))
    s += pill(c + 110, top + 43, "operator signs", t)
    s.append(arrow(c - 100, bottom, c - 100, top, t, "mute", 2.5))
    s.append(caption(c - 86, top + 92, "bought tokens", t, anchor="start"))
    s.append(caption(c - 86, top + 120, "stay in the vault", t, anchor="start"))

    # Forward: from the vault down the column gap and along row 2 to the destination.
    xg = COLS[2] - GAP / 2
    mid1 = r1 + CH / 2
    s.append(line([(COLS[2] - PAD, r0 + CH - 40), (xg, r0 + CH - 40), (xg, mid1), (COLS[0] + CW + PAD, mid1)], t, width=4.5))
    s.append(caption((COLS[0] + CW + xg) / 2, mid1 - 14, "forward", t, "accent", 600))

    # Withdraw: the owner takes funds out at any time, over the top.
    lane = 50
    w0 = COLS[0] + CW / 2
    s.append(line([(c, r0 - PAD), (c, lane), (w0, lane), (w0, r0 - PAD)], t, "mute", 2.5, "7 7"))
    s += pill((w0 + c) / 2, lane, "withdraw · owner · anytime, even when paused", t, "6 5")

    s.append(caption(W / 2, r1 + CH + 50, "The operator can trade and forward only inside the policy. It cannot withdraw.", t))
    return svg(t, r1 + CH + 80, s, "How a diversify vault works")


# --------------------------------------------------------------------------------------------------------------------
# 2. Roles
# --------------------------------------------------------------------------------------------------------------------

ROLES = [
    ("owner", "Owner",
     ["withdraw anything", "pause · unpause", "set operator", "set guardian", "edit the policy"],
     ["change the fee", "renounce", "ownership"]),
    ("operator", "Operator",
     ["wrap native", "swap within caps", "forward to", "allowed addresses", "capped gas refund"],
     ["withdraw", "send elsewhere", "call other", "contracts", "change policy", "act while paused"]),
    ("guardian", "Guardian",
     ["pause"],
     ["unpause", "move funds", "change anything"]),
]
# Lines that continue the item above them (no mark of their own).
CONTINUED = {"ownership", "allowed addresses", "contracts"}


def roles(t):
    y0, row, first = 40, 30, 236
    lines = max(max(len(a), len(b)) for _, _, a, b in ROLES)
    h = first + (lines - 1) * row + 34
    s = []
    for i, (kind, title, can, cannot) in enumerate(ROLES):
        x = COLS[i]
        s += card(i + 1, kind, title, "", x, y0, t, h=h)
        for col, items, mark, colour in ((x + 18, can, "✓", "accent"), (x + CW / 2 + 18, cannot, "✕", "mute")):
            s.append(caption(col, y0 + 196, "can" if mark == "✓" else "cannot", t, colour, 600, "start", 17))
            for j, item in enumerate(items):
                y = y0 + first + j * row
                if item not in CONTINUED:
                    s.append(caption(col, y, mark, t, colour, 700, "start", 17))
                s.append(caption(col + 20, y, item, t, "ink", 400, "start", 17))
    return svg(t, y0 + h + 40, s, "Who can do what in a diversify vault")


# --------------------------------------------------------------------------------------------------------------------
# 3. What every swap checks, in the order of swapV3
# --------------------------------------------------------------------------------------------------------------------

GATES = [
    ("operator", "Who", "operator · not paused"),
    ("dex", "Where", "allowed router · ≤ 4 hops"),
    ("policy", "What", "token out · hop tokens"),
    ("basket", "How much", "token in · trade & day caps"),
    ("pool", "Price", "allowed pools · TWAP floor"),
    ("vault", "Result", "received ≥ min out"),
]


def swap_checks(t):
    r0, r1 = 40, 390
    pos = [(COLS[0], r0), (COLS[1], r0), (COLS[2], r0), (COLS[2], r1), (COLS[1], r1), (COLS[0], r1)]
    s = []
    for i, ((kind, title, sub), (x, y)) in enumerate(zip(GATES, pos), 1):
        s += card(i, kind, title, sub, x, y, t)

    # The common revert lane between the rows.
    lane_top, lane_h = r0 + CH + 40, 50
    lane_right = COLS[2] + CW - 110
    s.append(f'<rect x="{M}" y="{lane_top}" width="{lane_right - M}" height="{lane_h}" rx="25" fill="{t["bg"]}" stroke="{t["mute"]}" stroke-width="2"/>')
    s.append(icon("stop", M + 34, lane_top + lane_h / 2, t["mute"], scale=0.7))
    s.append(caption(M + 66, lane_top + lane_h / 2 + 7, "revert · nothing moves", t, "mute", 600, "start", 20))
    for x, y in pos[:3]:
        s.append(arrow(x + CW / 2, y + CH + PAD, x + CW / 2, lane_top - 6, t, "mute", 2.5))
    for x, y in pos[3:]:
        s.append(arrow(x + CW / 2, y - PAD, x + CW / 2, lane_top + lane_h + 6, t, "mute", 2.5))

    # The path through the gates.
    m0, m1 = r0 + CH / 2, r1 + CH / 2
    s.append(arrow(COLS[0] + CW + PAD, m0, COLS[1] - PAD, m0, t))
    s.append(arrow(COLS[1] + CW + PAD, m0, COLS[2] - PAD, m0, t))
    xr = COLS[2] + CW - 50
    s.append(arrow(xr, r0 + CH + PAD, xr, r1 - PAD, t))
    s.append(arrow(COLS[2] - PAD, m1, COLS[1] + CW + PAD, m1, t))
    s.append(arrow(COLS[1] - PAD, m1, COLS[0] + CW + PAD, m1, t))
    end = r1 + CH + 70
    s.append(arrow(COLS[0] + CW / 2, r1 + CH + PAD, COLS[0] + CW / 2, end - 20 - 6, t))
    s += pill(COLS[0] + CW / 2, end, "Swapped", t, min_width=120)
    s.append(caption(COLS[1] + 20, end + 7, "Each gate has its own error; the list is under the picture.", t, anchor="start"))
    return svg(t, end + 50, s, "What a diversify vault checks on every swap, in order")


# --------------------------------------------------------------------------------------------------------------------
# 4. Life of a vault
# --------------------------------------------------------------------------------------------------------------------


def lifecycle(t):
    r0, r1 = 40, 400
    s = []
    s += card(1, "address", "Predicted", "address known · no code yet", COLS[0], r0, t)
    s += card(2, "vault", "Active", "operator trades in policy", COLS[1], r0, t, highlight=True)
    s += card(3, "pause", "Paused", "only the owner unpauses", COLS[2], r0, t)
    s += card(4, "stop", "Operator revoked", "service off · funds stay", COLS[1], r1, t)
    s += card(5, "owner", "Ownership pending", "two-step transfer", COLS[0], r1, t)

    m0 = r0 + CH / 2
    s.append(arrow(COLS[0] + CW + PAD, m0, COLS[1] - PAD, m0, t))
    s.append(caption(COLS[0] + CW + GAP / 2, m0 - 14, "create", t, "accent", 600))
    # Active <-> Paused.
    s.append(arrow(COLS[1] + CW + PAD, m0 - 18, COLS[2] - PAD, m0 - 18, t, "mute", 2.5))
    s.append(arrow(COLS[2] - PAD, m0 + 18, COLS[1] + CW + PAD, m0 + 18, t, "mute", 2.5))
    s.append(caption(COLS[1] + CW + GAP / 2, r0 + CH + 40, "pause: owner or guardian", t))
    # Active -> operator revoked.
    c1 = COLS[1] + CW / 2
    s.append(arrow(c1, r0 + CH + PAD, c1, r1 - PAD, t, "mute", 2.5))
    s += pill(c1, (r0 + CH + r1) / 2, "setOperator(0)", t)
    # Active -> ownership pending.
    s.append(arrow(COLS[1] + 30, r0 + CH + PAD, COLS[0] + CW - 30, r1 - PAD, t, "mute", 2.5))
    s.append(caption(COLS[0] + CW + 14, (r0 + CH + r1) / 2 - 4, "transferOwnership", t, anchor="end"))

    lane = r1 + CH + 50
    text = "The owner can withdraw in every state (a predicted vault: create it first)"
    s.append(f'<rect x="{M}" y="{lane - 22}" width="{W - 2 * M}" height="44" rx="22" fill="{t["bg"]}" stroke="{t["mute"]}" stroke-width="2" stroke-dasharray="6 5"/>')
    s.append(caption(W / 2, lane + 7, text, t, "ink", 500, size=20))
    return svg(t, lane + 50, s, "The life of a diversify vault")


# --------------------------------------------------------------------------------------------------------------------
# 5. One deposit: fee and limits
# --------------------------------------------------------------------------------------------------------------------


def fee_and_limits(t):
    r0, r1 = 110, 450
    s = []
    s += card(1, "deposit", "Deposit", "100 USDC to the vault", COLS[0], r0, t)
    s += card(2, "policy", "Caps", "on 100 · per trade · per day", COLS[1], r0, t)
    s += card(3, "basket", "Service fee", "≤ 1% · fixed at creation", COLS[2], r0, t)
    s += card(4, "dex", "Swap", "99 USDC in · TWAP floor", COLS[2], r1, t)
    s += card(5, "wallet", "Forward", "you or an allowed address", COLS[0], r1, t, highlight=True)

    m0, m1 = r0 + CH / 2, r1 + CH / 2
    s.append(arrow(COLS[0] + CW + PAD, m0, COLS[1] - PAD, m0, t))
    s.append(arrow(COLS[1] + CW + PAD, m0, COLS[2] - PAD, m0, t))
    c2 = COLS[2] + CW / 2
    # The fee leaves to the fee recipient, over the top.
    s.append(arrow(c2, r0 - PAD, c2, 50 + 20 + 6, t, "mute", 2.5))
    s += pill(c2, 50, "1 USDC → feeRecipient", t)
    s.append(arrow(c2, r0 + CH + PAD, c2, r1 - PAD, t))
    # Forward along row 2; the operator's gas refund is a separate, capped payment.
    s.append(arrow(COLS[2] - PAD, m1, COLS[0] + CW + PAD, m1, t, width=4.5))
    s.append(caption((COLS[0] + CW + COLS[2]) / 2, m1 - 14, "forward bought tokens", t, "accent", 600))
    refund_x = (COLS[0] + CW + COLS[2]) / 2 - 10
    s.append(arrow(COLS[2] - PAD, r1 + CH - 32, refund_x + pill_width("gas refund · capped per tx and per day") / 2 + 6, r1 + CH - 32, t, "mute", 2.5, "7 7"))
    s += pill(refund_x, r1 + CH - 32, "gas refund · capped per tx and per day", t, "6 5")
    s.append(caption(W / 2, r1 + CH + 50, "Example numbers. Caps count the gross 100; the TWAP floor and the swap use the 99 left after the fee.", t))
    return svg(t, r1 + CH + 80, s, "One deposit through a diversify vault: fee and limits")


DIAGRAMS = {
    "how-it-works": how_it_works,
    "roles": roles,
    "swap-checks": swap_checks,
    "lifecycle": lifecycle,
    "fee-and-limits": fee_and_limits,
}


def main() -> None:
    out = Path(__file__).resolve().parent.parent / "docs" / "media"
    out.mkdir(parents=True, exist_ok=True)
    written = []
    for name, render in DIAGRAMS.items():
        for suffix, theme in THEMES.items():
            path = out / f"{name}{suffix}.svg"
            path.write_bytes(render(theme).encode("utf-8"))
            written.append(path.name)
    print("written:", ", ".join(written))


if __name__ == "__main__":
    main()
