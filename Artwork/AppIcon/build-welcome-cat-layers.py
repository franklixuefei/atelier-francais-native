#!/usr/bin/env python3
"""Export the Quick Guide layers directly from the approved app icon outlines."""
from argparse import ArgumentParser
from copy import deepcopy
from pathlib import Path
import json
import xml.etree.ElementTree as ET


SVG = "http://www.w3.org/2000/svg"
ET.register_namespace("", SVG)
LAYERS = {
    "WelcomeCatF": "letter-f",
    "WelcomeCatR": "letter-r",
    "WelcomeCatN": "letter-n",
    "WelcomeCatCedilla": "letter-c-cedilla",
    "WelcomeCatI": "letter-i",
    "WelcomeCatS": "letter-s",
    "WelcomeCatLeftEar": "letter-left-A-ear",
    "WelcomeCatRightEar": "letter-right-A-ear",
}


def build_layers(source):
    root = ET.parse(source).getroot()
    motif = root.find(f'{{{SVG}}}g[@id="motif"]')
    lettering = motif.find(f'{{{SVG}}}g[@id="hand-lettered-word"]')
    by_id = {node.attrib["id"]: node for node in lettering}
    if len(lettering) != len(LAYERS) or set(by_id) != set(LAYERS.values()):
        raise ValueError("The approved spelling must contain exactly the expected eight outline groups")
    base = deepcopy(root)
    base.remove(base.find(f'{{{SVG}}}rect[@id="ivory-field"]'))
    base_motif = base.find(f'{{{SVG}}}g[@id="motif"]')
    base_motif.remove(base_motif.find(f'{{{SVG}}}g[@id="hand-lettered-word"]'))
    yield "WelcomeCatBase", base
    for name, node_id in LAYERS.items():
        canvas = ET.Element(root.tag, {key: root.attrib[key] for key in ("width", "height", "viewBox")})
        group = ET.SubElement(canvas, motif.tag, motif.attrib)
        letters = ET.SubElement(group, lettering.tag, lettering.attrib)
        letters.append(deepcopy(by_id[node_id]))
        yield name, canvas


def main():
    parser = ArgumentParser(description=__doc__)
    parser.add_argument("--check", action="store_true", help="Fail if the checked-in layers have drifted")
    args = parser.parse_args()
    artwork = Path(__file__).resolve().parent
    assets = artwork.parent.parent / "App" / "Assets.xcassets"
    contents = {
        "images": [{"filename": "layer.svg", "idiom": "universal"}],
        "info": {"author": "xcode", "version": 1},
        "properties": {"preserves-vector-representation": True},
    }
    for name, layer in build_layers(artwork / "atelier-francais-cat.svg"):
        folder = assets / f"{name}.imageset"
        ET.indent(layer)
        outputs = {
            folder / "layer.svg": ET.tostring(layer, encoding="utf-8") + b"\n",
            folder / "Contents.json": (json.dumps(contents, indent=2) + "\n").encode(),
        }
        for path, data in outputs.items():
            if args.check:
                if not path.is_file() or path.read_bytes() != data:
                    raise SystemExit(f"Out-of-date welcome cat layer: {path}")
            else:
                folder.mkdir(exist_ok=True)
                path.write_bytes(data)


if __name__ == "__main__":
    main()
