"""Select a single expected client image from verified installation media."""
from pathlib import Path
import sys
import xml.etree.ElementTree as ET

path, build, arch = sys.argv[1:]
matches = []
for image in ET.parse(path).findall("IMAGE"):
    windows = image.find("WINDOWS")
    if windows is None or windows.findtext("VERSION/BUILD") != build:
        continue
    if windows.findtext("ARCH") != {"x86": "0", "x64": "9"}[arch]:
        continue
    if windows.findtext("LANGUAGES/DEFAULT") != "en-US" or windows.findtext("INSTALLATIONTYPE") != "Client":
        continue
    edition = windows.findtext("EDITIONID")
    if build == "7601":
        if windows.findtext("VERSION/SPLEVEL") != "1" or edition not in ("Professional", "Enterprise"):
            continue
    elif edition != "EnterpriseEval":
        continue
    matches.append(int(image.attrib["INDEX"]))
if len(matches) != 1:
    raise SystemExit("Expected one matching Windows client edition, service pack and architecture")
ns = "urn:schemas-microsoft-com:unattend"
ET.register_namespace("", ns)
ET.register_namespace("wcm", "http://schemas.microsoft.com/WMIConfig/2002/State")
answer = ET.parse(Path(__file__).with_name("Autounattend.xml"))
for component in answer.iter(f"{{{ns}}}component"):
    component.set("processorArchitecture", "amd64" if arch == "x64" else "x86")
    component.set("publicKeyToken", "31bf3856ad364e35")
answer.find(f".//{{{ns}}}MetaData/{{{ns}}}Value").text = str(matches[0])
answer.write(sys.stdout.buffer, encoding="utf-8", xml_declaration=True)
