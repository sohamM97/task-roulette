"""Draws the rank characters shown on the Stats tab.

There are 48 images: 3 classes x 2 genders x 8 ranks. Each is drawn as an SVG,
and headless Chrome converts it to a transparent WebP. For example,
"mage_female_0.webp" is the female Mage at the first rank, Initiate. Three more
images, such as "change_mage.webp", are the "Change character" button's icons.

The app only reads the finished images, so run this only to change the art:

    python3 tool/draw_rank_characters.py             # rewrite the images
    python3 tool/draw_rank_characters.py --preview p.html   # one page of all 48

The first command needs `google-chrome` on the PATH. After adding a rank or a
class, update RankConfig.tiers or RankClass in lib/data/xp_config.dart too.
"""

import argparse
import base64
import json
import math
import re
import subprocess
import tempfile
from pathlib import Path

OUTPUT_DIR = Path(__file__).resolve().parent.parent / "assets/rank_characters"

# The drawing area, and the size of the finished image at twice that scale.
VIEW_BOX = "-8 -14 216 230"
IMAGE_WIDTH = 432
IMAGE_HEIGHT = 460

RANKS = {
    "warrior": ["Apprentice", "Squire", "Knight", "Vanguard", "Champion",
                "Warlord", "Conqueror", "Mythic"],
    "adventurer": ["Novice", "Adventurer", "Pathfinder", "Sentinel", "Champion",
                   "Vanquisher", "Paragon", "Mythic"],
    "mage": ["Initiate", "Acolyte", "Scribe", "Enchanter", "Sorcerer",
             "Archmage", "Sage", "Mythic"],
}
GENDERS = ["male", "female"]
TOP_TIER = 7

# --- Colours ---

INK = "#2b1d3a"
SKIN = "#ffd9bd"
WHITE = "#fff"
WOOD = "#a8703f"
DARK_WOOD = "#8a5a34"
RED = "#c0392b"
GOLD = "#ffd44d"
DEEP_GOLD = "#efc04a"
BUCKLE_GOLD = "#e8b93c"
PALE_GOLD = "#ffe58a"
MINT = "#7df0b5"
FOREST = "#2f6b4a"
LENS_BLUE = "#7fd0e0"

GLOW = {"warrior": "#ff9a5c", "adventurer": MINT, "mage": "#9ab8ff"}
HAIR = {"warrior": "#8a4b2a", "adventurer": "#e0a040", "mage": "#5a4a9c"}

OUTLINE = (f'stroke="{INK}" stroke-width="3" stroke-linejoin="round" '
           'stroke-linecap="round"')
NO_OUTLINE = ""

# --- Basic shapes. Each returns SVG markup. ---


def path(d: str, fill: str, style: str = OUTLINE) -> str:
    """A filled path; `d` is SVG path data."""
    return f'<path d="{d}" fill="{fill}" {style}/>'


def line(d: str, colour: str, width: float, extra: str = "") -> str:
    """An unfilled path with round ends; `extra` is more SVG attributes."""
    return (f'<path d="{d}" fill="none" stroke="{colour}" '
            f'stroke-width="{width}" stroke-linecap="round" {extra}/>')


def circle(x: float, y: float, radius: float, fill: str,
           style: str = OUTLINE) -> str:
    """A circle centred on (x, y)."""
    return f'<circle cx="{x}" cy="{y}" r="{radius}" fill="{fill}" {style}/>'


def ellipse(x: float, y: float, rx: float, ry: float, fill: str,
            style: str = OUTLINE) -> str:
    """An ellipse centred on (x, y)."""
    return (f'<ellipse cx="{x}" cy="{y}" rx="{rx}" ry="{ry}" fill="{fill}" '
            f'{style}/>')


def rect(x: float, y: float, width: float, height: float, corner: float,
         fill: str) -> str:
    """An outlined rectangle; `corner` is the corner radius."""
    return (f'<rect x="{x}" y="{y}" width="{width}" height="{height}" '
            f'rx="{corner}" fill="{fill}" {OUTLINE}/>')


def group(transform: str, *parts: str) -> str:
    """The parts with one SVG transform applied to all of them."""
    return f'<g transform="{transform}">{"".join(parts)}</g>'


def in_right_hand(*parts: str, angle: int = 18) -> str:
    """The parts tilted around the hand on the right of the image."""
    return group(f"rotate({angle} 144 170)", *parts)


def mirrored(*parts: str) -> str:
    """The parts flipped left to right."""
    return group("translate(200 0) scale(-1 1)", *parts)


def star(x: float, y: float, size: float, fill: str = PALE_GOLD) -> str:
    """A four-pointed sparkle centred on (x, y)."""
    return path(
        f"M{x} {y - size}Q{x} {y} {x + size} {y}Q{x} {y} {x} {y + size}"
        f"Q{x} {y} {x - size} {y}Q{x} {y} {x} {y - size}Z",
        fill, NO_OUTLINE)


# --- Head ---


def male_face() -> str:
    """A wide jaw, thick eyebrows and visible ears."""
    parts = [
        ellipse(49, 100, 7, 9, SKIN),
        ellipse(151, 100, 7, 9, SKIN),
        path("M50 86C48 50 74 36 100 36S152 50 150 86L149 108"
             "C147 124 128 137 100 137S53 124 51 108Z", SKIN),
    ]
    for x, cheek_x in ((80, 66), (120, 134)):
        parts += [
            ellipse(x, 102, 6, 8.5, INK, NO_OUTLINE),
            circle(x + 2, 98, 2.6, WHITE, NO_OUTLINE),
            ellipse(cheek_x, 115, 6, 3, "#ff9d9d", 'opacity=".3"'),
        ]
    parts += [
        line("M69 89L88 91M131 89L112 91", INK, 5),
        line("M91 119Q101 125 110 117", INK, 3),
    ]
    return "".join(parts)


def female_face() -> str:
    """A round jaw, larger eyes and lashes."""
    parts = [
        path("M50 88C48 50 74 36 100 36S152 50 150 88"
             "C150 122 128 136 100 136S50 122 50 88Z", SKIN),
    ]
    for x, cheek_x in ((80, 67), (120, 133)):
        parts += [
            ellipse(x, 100, 7.5, 11, INK, NO_OUTLINE),
            circle(x + 2.5, 95, 3.2, WHITE, NO_OUTLINE),
            circle(x - 2.5, 105, 1.6, WHITE, NO_OUTLINE),
            ellipse(cheek_x, 114, 7, 4, "#ff9d9d", 'opacity=".65"'),
        ]
    parts += [
        line("M73 93L67 89M72 98L66 96M127 93L133 89M128 98L134 96", INK, 3),
        line("M94 116Q100 122 106 116", INK, 3),
    ]
    return "".join(parts)


def beard(colour: str, long: bool = False) -> str:
    """A full beard with the mouth drawn over it."""
    chin = ("134 124 152 100 174C76 152 50 134 51 104Z" if long
            else "128 128 145 100 146C72 145 50 128 51 104Z")
    return (path("M51 104C60 114 72 113 84 112Q100 107 116 112"
                 f"C128 113 140 114 149 104C150 {chin}", colour)
            + line("M90 121Q100 128 110 121", INK, 3))


def goatee(colour: str) -> str:
    """A small beard on the chin."""
    return path("M88 128Q100 124 112 128Q110 144 100 147Q90 144 88 128Z", colour)


def braids(colour: str) -> str:
    """Two braids over the shoulders, tied with red bands."""
    parts = []
    for x in (52, 148):
        parts += [ellipse(x, y, 9, 8.5, colour) for y in (122, 136, 149)]
        parts += [
            rect(x - 7, 155, 14, 6, 2, RED),
            path(f"M{x - 6} 161H{x + 6}L{x} 174Z", colour),
        ]
    return "".join(parts)


def hair(rank_class: str, gender: str, colour: str) -> str:
    """The hair in front of the face."""
    shapes = {
        ("warrior", "male"):
            "M48 92C40 62 50 44 62 40L60 26L78 32L86 16L100 28L118 16L122 32"
            "L142 26L138 42C152 50 160 66 152 92L144 74L134 82L126 66L112 78"
            "L100 62L88 78L76 66L68 82L58 74Z",
        ("warrior", "female"):
            "M46 120C36 60 60 28 100 28S164 60 154 120C146 112 142 94 140 78"
            "C126 76 108 66 96 52C92 66 74 78 60 80C58 96 54 112 46 120Z",
        ("adventurer", "male"):
            "M49 88C40 56 58 34 76 33L80 22L92 30L104 18L112 29L128 24L130 36"
            "C150 42 160 62 151 88L143 74L132 78L124 66L112 74L104 62L90 74"
            "L80 64L70 78L58 74Z",
        ("adventurer", "female"):
            "M47 98C38 56 64 28 100 28C140 28 162 58 153 98C146 92 144 82 142 72"
            "C130 76 112 72 104 58C98 72 78 80 60 74C58 84 54 92 47 98Z",
        ("mage", "male"):
            "M49 88C40 52 66 28 102 28C140 26 160 56 151 88L143 72"
            "C124 74 104 66 92 54C86 66 72 74 58 74Z",
        ("mage", "female"):
            "M46 126C36 60 62 28 100 28S164 60 154 126C146 122 142 108 142 78"
            "C128 72 116 66 110 56C100 70 78 76 58 78C58 108 54 122 46 126Z",
    }
    drawing = path(shapes[rank_class, gender], colour)
    if (rank_class, gender) == ("adventurer", "female"):
        drawing += braids(colour) + path(
            "M100 30C98 18 108 12 116 14C110 18 110 24 112 30Z", colour)
    return drawing


def head(rank_class: str, gender: str, tier: int, *, goatee_from: int,
         beard_from: int, long_beard_from: int = TOP_TIER + 1,
         hair_colour: str = "") -> str:
    """The face, hair and, on men, the beard for a tier.

    Args:
        rank_class (str): A key of RANKS.
        gender (str): One of GENDERS.
        tier (int): The rank, from 0 to TOP_TIER.
        goatee_from (int): The first tier at which a man has a goatee.
        beard_from (int): The first tier at which a man has a full beard.
        long_beard_from (int): The first tier at which that beard is long.
        hair_colour (str): Used in place of the class's hair colour if set.

    Returns:
        str: SVG markup.
    """
    colour = hair_colour or HAIR[rank_class]
    if gender == "female":
        return female_face() + hair(rank_class, gender, colour)
    facial_hair = ""
    if tier >= beard_from:
        facial_hair = beard(colour, long=tier >= long_beard_from)
    elif tier >= goatee_from:
        facial_hair = goatee(colour)
    return male_face() + facial_hair + hair(rank_class, gender, colour)


# --- Body and shared gear ---


def body(main: str, trim: str, legs: str, boots: str) -> str:
    """A tunic with a belt, legs and boots."""
    return "".join([
        rect(82, 168, 14, 24, 5, legs),
        rect(104, 168, 14, 24, 5, legs),
        path("M78 194Q78 182 88 182H97V196H80Z", boots),
        path("M122 194Q122 182 112 182H103V196H120Z", boots),
        path("M78 134H122L127 176Q100 184 73 176Z", main),
        rect(75, 162, 50, 7, 2, trim),
    ])


def robe(main: str, trim: str) -> str:
    """A long robe with a stripe down the front."""
    boots = "#5a4632"
    return "".join([
        ellipse(86, 194, 10, 6, boots),
        ellipse(114, 194, 10, 6, boots),
        path("M78 134L122 134C130 156 136 174 138 190Q100 200 62 190"
             "C64 174 70 156 78 134Z", main),
        path("M95 136L105 136L108 194L92 194Z", trim),
    ])


def arms(sleeve: str) -> str:
    """Both arms, with hands at (60, 170) and (140, 170)."""
    return "".join([
        group("rotate(28 76 142)", rect(68, 138, 15, 32, 7, sleeve)),
        circle(60, 170, 7.5, SKIN),
        group("rotate(-28 124 142)", rect(117, 138, 15, 32, 7, sleeve)),
        circle(140, 170, 7.5, SKIN),
    ])


def sword(blade: str, hilt: str, half_width: int = 5, length: int = 62) -> str:
    """A sword in the right hand."""
    left, right = 144 - half_width, 144 + half_width
    shoulder = 170 - length
    return in_right_hand(
        path(f"M{left} 164V{shoulder}L144 {shoulder - 12}L{right} {shoulder}"
             "V164Z", blade),
        rect(132, 162, 24, 6, 3, hilt),
        rect(141, 166, 6, 14, 3, hilt))


def shield(face: str, emblem: str) -> str:
    """A shield with a star on it, in the left hand."""
    return (path("M36 150Q50 150 56 143Q62 150 76 150"
                 "Q78 180 56 192Q34 180 36 150Z", face)
            + star(56, 166, 11, emblem))


def wings(colour: str) -> str:
    """A pair of wings behind the body."""
    wing = path("M78 145C40 95 8 90 2 104C2 118 10 122 16 122C10 130 18 138 26 137"
                "C24 146 34 152 42 149C46 160 66 164 78 160Z", colour)
    return wing + mirrored(wing)


# --- Classes. Each function draws one tier, back to front. ---


def draw_warrior(gender: str, tier: int) -> str:
    """The warrior: a stick, then a sword and armour, then a crown and wings."""
    armour, trim = [
        ("#c98a55", "#7a4a2a"), ("#b5583f", "#6b3a22"),
        ("#b9c4d6", DARK_WOOD), ("#b9c4d6", RED), ("#c9d3e3", BUCKLE_GOLD),
        ("#5b5470", RED), (DEEP_GOLD, RED), ("#fff6de", DEEP_GOLD),
    ][tier]
    has_armour = tier >= 2
    is_warlord = tier == 5
    parts = []

    if gender == "female":
        ponytail = "M74 44C28 34 8 84 26 142C38 134 50 130 56 116Z"
        parts.append(path(ponytail, HAIR["warrior"]))
    if tier == TOP_TIER:
        parts.append(wings("#fff3c4"))
    if tier >= 4:
        parts.append(path(
            "M74 136L126 136C146 160 152 182 154 194Q128 186 100 194"
            "Q72 186 46 194C48 182 54 160 74 136Z",
            "#7d1f2b" if is_warlord else RED))

    legs = armour if has_armour else "#6d5a7a"
    boots = trim if tier >= 5 else "#77809a" if has_armour else "#6b4226"
    parts += [body(armour, trim, legs, boots), arms(armour)]

    if has_armour:
        parts += [ellipse(73, 142, 12, 9, armour), ellipse(127, 142, 12, 9, armour)]
        if is_warlord:
            parts += [path("M62 138L52 122L74 132Z", "#ddd6ee"),
                      path("M138 138L148 122L126 132Z", "#ddd6ee")]
        else:
            parts.append(path("M100 142L110 150L100 160L90 150Z", trim))

    parts.append([
        in_right_hand(rect(141, 112, 6, 66, 3, WOOD)),
        sword("#cf9a62", DARK_WOOD, length=50),
        sword("#e8f0ff", BUCKLE_GOLD, length=58),
        sword("#e8f0ff", BUCKLE_GOLD, length=62),
        sword("#e8f0ff", BUCKLE_GOLD, half_width=6, length=66),
        sword("#e8f0ff", BUCKLE_GOLD, half_width=10, length=82),
        sword("#ffe9a8", BUCKLE_GOLD, half_width=8, length=78),
        sword("#ffb347", "#fff1a8", half_width=9, length=86) + star(172, 78, 9),
    ][tier])
    if tier == 1:
        parts += [circle(56, 168, 15, WOOD), circle(56, 168, 5, "#d9dfea")]
    elif tier == TOP_TIER:
        parts.append(shield("#fff6de", DEEP_GOLD))
    elif has_armour and not is_warlord:
        parts.append(shield(RED if tier == 6 else "#4d79c7", PALE_GOLD))

    parts.append(head("warrior", gender, tier, goatee_from=4, beard_from=5))

    helmets = {2: "#b9c4d6", 3: "#b9c4d6", 4: "#dfe6f2", 5: "#5b5470"}
    if tier in helmets:
        if tier in (3, 4):
            parts.append(path(
                "M100 34C92 6 120 -2 142 14C128 14 120 24 112 36Z", "#d8432f"))
        parts += [
            path("M44 96C36 48 64 24 100 24S164 48 156 96L144 92"
                 "Q146 74 138 70H62Q54 74 56 92Z", helmets[tier]),
            path("M94 24H106V72L100 80L94 72Z", "#8d99b0" if tier == 2 else trim),
        ]
        if is_warlord:
            horn = path("M52 52C30 48 22 30 28 14C36 28 48 32 64 34Z", "#ece3cf")
            parts += [horn, mirrored(horn)]
    if tier >= 6:
        parts += [
            path("M62 46L58 16L78 30L100 8L122 30L142 16L138 46Q100 36 62 46Z",
                 GOLD),
            circle(100, 30, 5, "#e0405a"),
        ]
    return "".join(parts)


def draw_adventurer(gender: str, tier: int) -> str:
    """The adventurer: a plain tunic, then hiking gear, then a magic bow."""
    tunic = ["#8fbf6a", "#6fa85a", "#c99a55", "#3f8f63", "#3f8f63", "#2e6f78",
             "#2b7f6a", "#f4fff4"][tier]
    is_top = tier == TOP_TIER
    is_hiker = tier in (1, 2)
    has_bow = tier >= 3
    parts = []

    if is_top:
        parts.append(wings("#c9ffe4"))
    if is_hiker:
        parts += [rect(60, 128, 80, 48, 14, "#a8653a"),
                  rect(64, 120, 72, 14, 7, "#d9b27a")]
    if has_bow:
        cloak = {3: FOREST, 4: FOREST, 5: "#1f4a57", 6: "#1c5f55", 7: "#7fdcb0"}
        parts.append(path(
            "M74 134H126C142 156 148 176 150 190Q124 182 100 190"
            "Q76 182 50 190C52 176 58 156 74 134Z", cloak[tier]))

    parts += [
        body(tunic,
             trim=DEEP_GOLD if is_top else "#7a5230",
             legs="#d8efe2" if is_top else "#7d6a55",
             boots=DEEP_GOLD if is_top else "#5e3b22"),
        arms(tunic),
    ]
    if is_hiker:
        parts += [
            line("M84 135L88 164M116 135L112 164", INK, 5),
            in_right_hand(rect(141, 96, 6, 98, 3, WOOD), angle=8),
        ]
    if tier == 2:
        parts += [
            group("rotate(-12 54 168)", rect(38, 156, 32, 24, 2, "#f6e3b4")),
            '<path d="M42 174L50 164L56 170L64 160" fill="none" '
            f'stroke="{RED}" stroke-width="2.5" stroke-dasharray="4 3"/>',
        ]
    if has_bow:
        bow = {3: WOOD, 4: "#d9a441", 5: LENS_BLUE, 6: MINT, 7: "#ffe27a"}
        curve = "M146 108Q182 160 146 208"
        parts += [
            line(curve, INK, 10),
            line(curve, bow[tier], 5),
            f'<path d="M146 108V208" stroke="{WHITE}" stroke-width="1.5"/>',
        ]
        if tier >= 4:
            parts += [line("M104 168H168", MINT, 5),
                      path("M180 168L166 160V176Z", "#eafff5")]
        scarf = {3: FOREST, 4: RED, 5: BUCKLE_GOLD, 6: BUCKLE_GOLD, 7: DEEP_GOLD}
        parts.append(path("M78 134Q100 150 122 134L118 146Q100 156 82 146Z",
                          scarf[tier]))

    parts.append(head("adventurer", gender, tier, goatee_from=4, beard_from=6))

    if is_hiker or tier == 4:
        brim, crown = (DARK_WOOD, WOOD) if is_hiker else (FOREST, "#3f8f63")
        parts += [
            ellipse(100, 56, 66, 12, brim),
            path("M66 54C66 24 80 16 100 20S134 24 134 54Q100 62 66 54Z", crown),
            path("M66 46Q100 56 134 46V54Q100 63 66 54Z", RED),
        ]
    if tier == 3:
        hoods = {
            "male": "M46 90C36 46 62 18 100 18S164 46 154 90L142 72"
                    "Q124 52 100 52T58 72Z",
            "female": "M44 104C32 50 60 18 100 18S168 50 156 104"
                      "C150 98 146 84 144 72Q124 50 100 50T56 72"
                      "C54 84 50 98 44 104Z",
        }
        parts.append(path(hoods[gender], FOREST))
    if tier == 4:
        parts.append(path("M130 48C148 40 158 22 154 6C140 14 130 28 126 46Z", GOLD))
    if tier == 5:
        parts += [
            rect(50, 60, 100, 9, 4, "#4a3426"),
            circle(82, 62, 14, LENS_BLUE),
            circle(118, 62, 14, LENS_BLUE),
            circle(78, 58, 4, WHITE, NO_OUTLINE),
            circle(114, 58, 4, WHITE, NO_OUTLINE),
        ]
    if tier >= 6:
        parts += [path("M56 66Q100 48 144 66L142 74Q100 58 58 74Z", GOLD),
                  path("M100 46L108 58L100 70L92 58Z", MINT)]
        if gender == "female":
            leaf = path("M54 66C38 60 32 46 34 36C44 42 54 48 60 58Z", MINT)
            parts += [leaf, mirrored(leaf)]
    if tier >= 5:
        parts += [line(gust, "#c9ffe9", 4, 'opacity=".85"') for gust in (
            "M14 140Q30 126 40 140T62 146", "M20 186Q60 214 120 204T186 184")]
    return "".join(parts)


def draw_mage(gender: str, tier: int) -> str:
    """The mage: a book, then a wand, then a hat, a staff and a magic circle."""
    main, trim = [
        ("#b9a98c", "#8f7f62"), ("#7f8fc4", "#dfe4ff"), ("#6a78c0", "#f0dca0"),
        ("#6d56b5", "#c9b6ff"), ("#5a3fa8", GOLD), ("#3f3190", GOLD),
        ("#e9e4ff", "#8f7be0"), ("#2a2068", "#9ab8ff"),
    ][tier]
    parts = []

    if tier >= 6:
        parts.append(
            '<g fill="none" stroke="#bcd0ff" stroke-width="3" opacity=".9">'
            '<circle cx="100" cy="110" r="92"/>'
            '<circle cx="100" cy="110" r="80" stroke-dasharray="10 7"/></g>')
    if tier == TOP_TIER:
        for degrees in range(0, 360, 45):
            angle = math.radians(degrees)
            parts.append(star(100 + 92 * math.cos(angle),
                              110 + 92 * math.sin(angle), 12))

    parts += [robe(main, trim), arms(main)]
    if tier in (4, 5, 7):
        parts += [star(x, y, 5)
                  for x, y in ((78, 170), (124, 178), (74, 186), (120, 156))]

    if tier in (0, 2):
        parts.append(group(
            "rotate(-10 56 170)",
            rect(38, 152, 34, 30, 3, "#a8453a" if tier == 0 else "#3f6fb5"),
            rect(43, 156, 24, 22, 1, "#fff4d6")))
    if tier == 1:
        parts += [in_right_hand(rect(142, 132, 4, 42, 2, WOOD)), star(158, 122, 9)]
    if tier == 2:
        parts.append(path(
            "M140 170C150 140 164 124 174 120C174 140 160 156 144 172Z", WHITE))
    if tier == 3:
        parts += [star(52, 152, 13, "#ff9ee0"), star(40, 130, 7),
                  star(150, 150, 13, "#8fe4ff"), star(166, 130, 8)]
    if tier >= 4:
        gem = {4: "#ff7ad1", 5: "#6fd3ff", 6: "#fff2a8", 7: "#ffffff"}
        parts.append(in_right_hand(
            rect(143, 82, 6, 114, 3, DARK_WOOD if tier < 6 else GOLD),
            path("M132 84C126 66 136 54 146 54S166 66 160 84L152 80H140Z", GOLD),
            circle(146, 68, 9, gem[tier]),
            angle=17))
    if tier >= 5:
        parts += [circle(36, 96, 8, "#ff8a5c"), circle(26, 130, 7, "#6fd3ff"),
                  circle(42, 160, 7, "#9dff9a")]

    parts.append(head(
        "mage", gender, tier, goatee_from=3, beard_from=5, long_beard_from=6,
        hair_colour={6: "#f4f1ff", 7: "#a9c4ff"}.get(tier, "")))

    if tier == 1:
        hoods = {
            # Worn down, around the neck.
            "male": "M62 136Q100 160 138 136L132 150Q100 168 68 150Z",
            "female": "M44 108C34 52 62 20 100 20S166 52 156 108"
                      "C150 100 146 86 144 74Q124 52 100 52T56 74"
                      "C54 86 50 100 44 108Z",
        }
        parts.append(path(hoods[gender], main))
    if tier == 2:
        parts.append(
            '<g fill="none" stroke="#3b2c55" stroke-width="3">'
            '<circle cx="80" cy="100" r="14"/><circle cx="120" cy="100" r="14"/>'
            '<path d="M94 99H106"/></g>')
    if tier in (3, 4, 5):
        brim_width = {3: 62, 4: 66, 5: 74}[tier]
        tip = "132 -10C120 6 " if tier == 5 else "118 2C112 14 "
        parts += [
            ellipse(100, 58, brim_width, 13, main),
            path(f"M62 56C70 30 84 8 {tip}128 34 138 56Q100 66 62 56Z", main),
            path("M64 46Q100 58 135 46L138 56Q100 66 62 56Z", GOLD),
        ]
        if tier >= 4:
            parts += [star(92, 32, 7), star(112, 22, 5)]
    if tier == 6:
        parts += [path("M58 62Q100 44 142 62L140 70Q100 54 60 70Z", GOLD),
                  circle(100, 54, 7, "#8f7be0")]
    if tier == TOP_TIER:
        parts += [star(100, 40, 18, "#ffe27a"), star(66, 50, 9, WHITE),
                  star(134, 50, 9, WHITE)]
    return "".join(parts)


DRAW = {"warrior": draw_warrior, "adventurer": draw_adventurer, "mage": draw_mage}

# --- Whole image ---


def aura(rank_class: str, tier: int) -> str:
    """The glow behind the character, from the fourth rank up."""
    sizes = {3: (70, .25), 4: (80, .4), 5: (88, .55), 6: (96, .7), 7: (104, .9)}
    if tier not in sizes:
        return ""
    radius, opacity = sizes[tier]
    colour = GLOW[rank_class]
    return (
        f'<defs><radialGradient id="aura"><stop offset="0" stop-color="{colour}"/>'
        f'<stop offset=".55" stop-color="{colour}" stop-opacity=".55"/>'
        f'<stop offset="1" stop-color="{colour}" stop-opacity="0"/>'
        '</radialGradient></defs>'
        f'<circle cx="100" cy="115" r="{radius}" fill="url(#aura)" '
        f'opacity="{opacity}"/>')


def character_svg(rank_class: str, gender: str, tier: int) -> str:
    """A complete SVG image of one character."""
    # The top two ranks float above their shadow.
    lift = {6: 4, 7: 10}.get(tier, 0)
    figure = DRAW[rank_class](gender, tier)
    if tier == TOP_TIER and rank_class != "mage":
        figure += ('<ellipse cx="100" cy="21" rx="30" ry="7" fill="none" '
                   'stroke="#ffe27a" stroke-width="5"/>')
    sparkles = [(20, 60, 8), (182, 52, 7), (186, 120, 6), (14, 176, 7),
                (170, 196, 6)][:max(0, tier - 2)]
    return "".join([
        f'<svg xmlns="http://www.w3.org/2000/svg" width="{IMAGE_WIDTH}" '
        f'height="{IMAGE_HEIGHT}" viewBox="{VIEW_BOX}">',
        aura(rank_class, tier),
        f'<ellipse cx="100" cy="203" rx="{40 - lift}" ry="6" opacity=".25"/>',
        group(f"translate(0 {-lift})", figure),
        *(star(x, y, size) for x, y, size in sparkles),
        "</svg>",
    ])


def all_characters() -> dict[str, str]:
    """The SVG of every character, by file name without its extension."""
    return {
        f"{rank_class}_{gender}_{tier}": character_svg(rank_class, gender, tier)
        for rank_class in RANKS
        for gender in GENDERS
        for tier in range(TOP_TIER + 1)
    }


# --- "Change character" button ---

# One symbol per class, drawn on a 24x24 grid around the point (12, 11.4).
CLASS_SYMBOLS = {
    # A helmet with a T-shaped opening.
    "warrior":
        "M12 4.2C8.6 4.2 6.6 6.6 6.6 9.8V15.2L10.4 18.6H13.6L17.4 15.2V9.8"
        "C17.4 6.6 15.4 4.2 12 4.2Z"
        "M8.2 10H15.8V11.8H12.8V16.4H11.2V11.8H8.2Z",
    # A pointed hood with two eyes in the opening.
    "adventurer":
        "M12 3.6C8.2 5.6 6 9.2 6 13C6 16.4 8.4 19 12 19S18 16.4 18 13"
        "C18 9.2 15.8 5.6 12 3.6Z"
        "M12 8.8C9.6 8.8 8.2 10.6 8.2 13S9.8 17 12 17S15.8 15.4 15.8 13"
        "S14.4 8.8 12 8.8Z"
        "M10.3 11.95A1.05 1.05 0 1 0 10.3 14.05A1.05 1.05 0 1 0 10.3 11.95Z"
        "M13.7 11.95A1.05 1.05 0 1 0 13.7 14.05A1.05 1.05 0 1 0 13.7 11.95Z",
    # A bent wizard hat with a star on it, above its brim.
    "mage":
        "M7.4 14.2C8.6 10.4 9.8 6.8 12.6 4.6C14.4 3.4 16.6 3.8 17.8 5.6"
        "C16.4 5.4 15.2 5.8 14.8 6.8C15 9.4 15.8 11.8 16.8 14.2Z"
        "M11.9 8.6L11.2 10.3L9.5 11L11.2 11.7L11.9 13.4L12.6 11.7L14.3 11"
        "L12.6 10.3Z"
        "M4 15.4C8 14.6 16 14.6 20 15.4C20.4 17.2 17 18.4 12 18.4"
        "S3.6 17.2 4 15.4Z",
}


def change_icon_svg(rank_class: str) -> str:
    """The class's symbol inside two circling arrows, in black on nothing.

    The app draws it in the app bar's icon colour.
    """
    arrow = (
        '<path d="M2.3 9.4A10 10 0 0 1 19.9 5.8" fill="none" stroke="#000" '
        'stroke-width="1.9"/><path d="M22.2 4L17.5 7.7L22 8.5Z"/>')
    # The hat's wide brim would touch the arrows at the larger scale.
    scale = .72 if rank_class == "mage" else .9
    return (
        '<svg xmlns="http://www.w3.org/2000/svg" width="112" height="112" '
        'viewBox="-0.5 -0.5 25 25">'
        f'{arrow}<g transform="rotate(180 12 12)">{arrow}</g>'
        f'<g transform="translate(12 12) scale({scale}) translate(-12 -11.4)">'
        f'<path fill-rule="evenodd" d="{CLASS_SYMBOLS[rank_class]}"/></g></svg>')


# --- Export ---


def all_images() -> dict[str, str]:
    """The SVG of every character and button icon, by file name."""
    icons = {f"change_{rank_class}": change_icon_svg(rank_class)
             for rank_class in RANKS}
    return all_characters() | icons


def data_url(svg: str) -> str:
    """The SVG as a URL that an <img> can load."""
    return "data:image/svg+xml;base64," + base64.b64encode(svg.encode()).decode()


def preview_page() -> str:
    """An HTML page with every character on the rank card's purple."""
    rows = []
    for rank_class, titles in RANKS.items():
        for gender in GENDERS:
            cells = "".join(
                f'<div><img src="{data_url(character_svg(rank_class, gender, tier))}">'
                f"{title}</div>"
                for tier, title in enumerate(titles))
            rows.append(f"<section>{cells}</section>")
    return (
        "<!doctype html><meta charset=utf-8><style>"
        "body{margin:0;padding:12px;background:#4f3d74;color:#eaddff;"
        "font:15px sans-serif}section{display:flex;margin-bottom:8px}"
        "div{width:172px;text-align:center}img{width:166px;display:block;"
        "margin:auto}</style>" + "".join(rows))


# Draws each SVG on a canvas and leaves the WebP data on the page as JSON.
CONVERT_PAGE = """<!doctype html><body><script>
(async () => {
  const webp = {};
  for (const [name, url] of Object.entries(IMAGES)) {
    const image = new Image();
    image.src = url;
    await image.decode();
    const canvas = document.createElement('canvas');
    canvas.width = image.width;
    canvas.height = image.height;
    canvas.getContext('2d').drawImage(image, 0, 0);
    webp[name] = canvas.toDataURL('image/webp', 0.9).split(',')[1];
  }
  document.body.innerHTML = '<pre>' + JSON.stringify(webp) + '</pre>';
})().catch((error) => { document.body.textContent = 'Failed: ' + error; });
</script>"""


def write_images() -> None:
    """Converts every image to WebP and writes it to OUTPUT_DIR.

    Raises:
        SystemExit: Chrome did not return all the images. No file is changed.
    """
    svgs = all_images()
    urls = {name: data_url(svg) for name, svg in svgs.items()}
    with tempfile.TemporaryDirectory() as folder:
        page = Path(folder) / "convert.html"
        page.write_text(CONVERT_PAGE.replace("IMAGES", json.dumps(urls)))
        result = subprocess.run(
            ["google-chrome", "--headless", f"--user-data-dir={folder}/profile",
             "--timeout=15000", "--dump-dom", page.as_uri()],
            capture_output=True, text=True, timeout=60, check=True)
    match = re.search(r"<pre>(.*)</pre>", result.stdout, re.DOTALL)
    images = json.loads(match.group(1)) if match else {}
    if images.keys() != svgs.keys():
        raise SystemExit(f"Chrome returned no images: {result.stdout[-300:]}")
    OUTPUT_DIR.mkdir(parents=True, exist_ok=True)
    for name, data in images.items():
        (OUTPUT_DIR / f"{name}.webp").write_bytes(base64.b64decode(data))
    print(f"Wrote {len(images)} images to {OUTPUT_DIR}")


def main() -> None:
    """Reads the command line and writes the images or the preview page."""
    parser = argparse.ArgumentParser(description="Draws the rank characters.")
    parser.add_argument("--preview", type=Path, metavar="FILE",
                        help="write an HTML page of every character instead")
    args = parser.parse_args()
    if args.preview:
        args.preview.write_text(preview_page())
        print(f"Wrote {args.preview}")
    else:
        write_images()


if __name__ == "__main__":
    main()
