# Experimental optional helper. Run inside the isolated requirements environment:
# python -m PyInstaller --noconfirm --distpath /task/work/dist --workpath /task/work/build scripts/package-streamget.spec
from pathlib import Path
from PyInstaller.utils.hooks import collect_data_files, copy_metadata

repo = Path(SPECPATH).resolve().parent
datas = collect_data_files("streamget")
datas += copy_metadata("streamget", recursive=True)
datas += copy_metadata("truststore", recursive=True)

analysis = Analysis([str(repo / "scripts/flayer-streamget.py")], pathex=[str(repo / "scripts")],
                    binaries=[], datas=datas, hiddenimports=[], hookspath=[], hooksconfig={}, runtime_hooks=[],
                    excludes=["tkinter", "pytest"], noarchive=False)
archive = PYZ(analysis.pure)
executable = EXE(archive, analysis.scripts, [], exclude_binaries=True, name="flayer-streamget",
                 debug=False, bootloader_ignore_signals=False, strip=False, upx=False, console=True,
                 disable_windowed_traceback=False, argv_emulation=False, target_arch=None,
                 codesign_identity="-", entitlements_file=None)
collection = COLLECT(executable, analysis.binaries, analysis.datas, strip=False, upx=False, name="flayer-streamget")
application = BUNDLE(collection, name="FlayerStreamGet.app", bundle_identifier="app.flayer.backend.streamget",
                     info_plist={"CFBundleName":"FlayerStreamGet", "CFBundleVersion":"1",
                                 "CFBundleShortVersionString":"1.0", "LSBackgroundOnly":True},
                     codesign_identity="-")
