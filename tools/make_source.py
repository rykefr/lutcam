"""Genera source.json: la "fuente" de SideStore/AltStore para que la app se actualice desde el móvil.

Uso: python3 make_source.py <repo owner/name> <build number> <ipa path> <salida.json>
"""
import datetime
import json
import os
import sys

repo, build, ipa, out = sys.argv[1:5]
version = f"1.{build}"
raw = f"https://raw.githubusercontent.com/{repo}/main"
download = f"https://github.com/{repo}/releases/download/build-{build}/LutCam.ipa"
now = datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
size = os.path.getsize(ipa)
description = "Cámara con tus LUTs en directo. Fotos a máxima calidad directas a la galería."

source = {
    "name": "LUT Cam",
    "identifier": "com.lutcam.source",
    "subtitle": "La cámara con tus LUTs",
    "iconURL": f"{raw}/LutCam/Assets.xcassets/AppIcon.appiconset/icon.png",
    "website": f"https://github.com/{repo}",
    "apps": [
        {
            "name": "LUT Cam",
            "bundleIdentifier": "com.lutcam.app",
            "developerName": repo.split("/")[0],
            "subtitle": "La cámara con tus LUTs",
            "localizedDescription": description,
            "iconURL": f"{raw}/LutCam/Assets.xcassets/AppIcon.appiconset/icon.png",
            "tintColor": "E8A33D",
            "category": "photo-video",
            # Formato antiguo (AltStore 1.x / SideStore viejos)
            "version": version,
            "versionDate": now,
            "versionDescription": f"Build {build}",
            "downloadURL": download,
            "size": size,
            # Formato nuevo
            "versions": [
                {
                    "version": version,
                    "buildVersion": str(build),
                    "date": now,
                    "localizedDescription": f"Build {build}",
                    "downloadURL": download,
                    "size": size,
                    "minOSVersion": "17.0",
                }
            ],
            "appPermissions": {
                "entitlements": [],
                "privacy": {
                    "NSCameraUsageDescription": "LUT Cam usa la cámara para hacer fotos con tus LUTs.",
                    "NSPhotoLibraryAddUsageDescription": "LUT Cam guarda tus fotos y vídeos en la galería.",
                    "NSMicrophoneUsageDescription": "LUT Cam usa el micrófono para grabar el sonido de tus vídeos.",
                },
            },
        }
    ],
    "news": [],
}

with open(out, "w", encoding="utf-8") as f:
    json.dump(source, f, ensure_ascii=False, indent=2)
print(f"source.json -> {version} ({size} bytes)")
