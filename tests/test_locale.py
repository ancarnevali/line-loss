# Locale sanity (0.4.13: an edit once replaced a tip's title instead of its description).
# Reads locale/en/locale.cfg as the game does: [section] headers, key=value lines.
import collections
import pathlib

CFG = pathlib.Path(__file__).resolve().parent.parent / "locale" / "en" / "locale.cfg"


def sections():
    out, sec = collections.defaultdict(list), None
    for line in CFG.read_text(encoding="utf-8").splitlines():
        if line.startswith("["):
            sec = line.strip("[]")
        elif "=" in line and not line.startswith((";", "#")):
            out[sec].append(line.split("=", 1))
    return out


def test_no_key_twice_in_a_section():
    for sec, pairs in sections().items():
        counts = collections.Counter(k for k, _ in pairs)
        assert [k for k, n in counts.items() if n > 1] == [], sec


def test_every_tip_has_a_title_and_a_description():
    s = sections()
    names = {k for k, _ in s["tips-and-tricks-item-name"]}
    descs = {k for k, _ in s["tips-and-tricks-item-description"]}
    headings = {"line-loss-tips-advanced"}       # title only by design (prototypes/tips.lua)
    assert names - headings == descs


def test_tip_titles_are_short():
    # a title is a heading in the tips list; a sentence there means a misplaced description
    for k, v in sections()["tips-and-tricks-item-name"]:
        assert len(v) <= 60, k
