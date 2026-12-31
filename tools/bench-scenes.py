"""Generate deterministic inputs in a directory passed as the first argument."""
from pathlib import Path
import sys

folder = Path(sys.argv[1])
folder.mkdir(parents=True, exist_ok=True)
for scene in ("edges", "fills", "layers", "gradient", "opaque", "blur"):
    body = '<svg xmlns="http://www.w3.org/2000/svg" width="1024" height="768">'
    if scene == "gradient":
        body += '<linearGradient id="g" y2="1"><stop stop-color="red"/><stop offset=".5" stop-color="blue"/><stop offset="1" stop-color="green"/></linearGradient>'
    if scene == "blur":
        body += '<filter id="b"><feGaussianBlur stdDeviation="6"/></filter><g filter="url(#b)">'
    for i in range(24 if scene in ("layers", "fills") else 4 if scene == "gradient" else 800):
        color = f"#{(i * 769763) % 2**24:06x}"
        if scene in ("layers", "fills"):
            attr = "opacity" if scene == "layers" else "fill-opacity"
            body += f'<rect width="100%" height="100%" fill="{color}" {attr}=".43"/>'
        elif scene == "gradient":
            body += '<rect width="100%" height="100%" fill="url(#g)"/>'
        else:
            opacity = "1" if scene == "opaque" else ".67"
            body += f'<circle cx="{i*157%1024}" cy="{i*71%768}" r="22.4" fill="{color}" opacity="{opacity}"/>'
    if scene == "blur":
        body += "</g>"
    (folder / f"{scene}.svg").write_text(body + "</svg>")

# Controls for the repeated-shape and full-coverage cases above.
for scene in ("varied", "overlap", "single-gradient"):
    body = '<svg xmlns="http://www.w3.org/2000/svg" width="1024" height="768">'
    if scene == "single-gradient":
        body += '<linearGradient id="g" y2="1"><stop stop-color="red"/><stop offset=".5" stop-color="blue"/><stop offset="1" stop-color="green"/></linearGradient>'
        body += '<rect width="100%" height="100%" fill="url(#g)"/>'
    elif scene == "overlap":
        for i in range(24):
            color = f"#{(i * 769763) % 2**24:06x}"
            body += f'<rect x="{i*11}" y="{i*7}" width="700" height="540" fill="{color}" opacity=".43"/>'
    else:
        for i in range(800):
            color = f"#{(i * 769763) % 2**24:06x}"
            body += f'<circle cx="{i*157%1024}.2" cy="{i*71%768}.6" r="{8+i%29}.4" fill="{color}" opacity=".67"/>'
    (folder / f"{scene}.svg").write_text(body + "</svg>")
