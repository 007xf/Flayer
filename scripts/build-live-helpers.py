#!/usr/bin/env python3
"""Build console-enabled nested helper apps with stable runtime paths on macOS."""
import argparse,json,pathlib,subprocess,sys
p=argparse.ArgumentParser();p.add_argument('--output',type=pathlib.Path,default=pathlib.Path('.build/live-helpers'))
a=p.parse_args();root=pathlib.Path(__file__).resolve().parent.parent
out=a.output.resolve();out.mkdir(parents=True,exist_ok=True)
def run(args):subprocess.run([str(x) for x in args],check=True)
venv=out/'venv';dist=out/'dist'
if not (venv/'bin/python').exists():run([sys.executable,'-m','venv',venv])
python=venv/'bin/python';run([python,'-m','pip','install','-r',root/'scripts/live-helper-requirements.txt'])
recipes=[('streamlink','FlayerStreamlink.app','streamlink_cli.main','main',['streamlink','streamlink_cli','certifi']),
         ('yt-dlp','FlayerYTDLP.app','yt_dlp','main',['yt_dlp','yt_dlp_ejs','certifi'])]
for name,bundle,module,function,packages in recipes:
 entry=out/(name+'-entry.py');entry.write_text(f'from {module} import {function}\nif __name__ == "__main__": {function}()\n')
 spec=out/(name+'.spec')
 spec.write_text('''from PyInstaller.utils.hooks import collect_all
parts=[collect_all(x) for x in PACKAGES]
a=Analysis([ENTRY],pathex=[],binaries=sum((x[1] for x in parts),[]),datas=sum((x[0] for x in parts),[]),hiddenimports=sum((x[2] for x in parts),[]),optimize=0)
pyz=PYZ(a.pure)
exe=EXE(pyz,a.scripts,[],exclude_binaries=True,name=NAME,console=True,argv_emulation=False,upx=False)
coll=COLLECT(exe,a.binaries,a.datas,name=NAME,upx=False)
app=BUNDLE(coll,name=BUNDLE,bundle_identifier=IDENTIFIER,info_plist={'LSUIElement':True})
'''.replace('PACKAGES',repr(packages)).replace('ENTRY',repr(str(entry))).replace('NAME',repr(name)).replace('BUNDLE,',repr(bundle)+',').replace('IDENTIFIER',repr('app.flayer.helper.'+name)))
 run([venv/'bin/pyinstaller','--noconfirm','--distpath',dist,'--workpath',out/('build-'+name),spec])
licenses=dist/'licenses';licenses.mkdir(exist_ok=True)
collector='''import importlib.metadata as m,pathlib,shutil,sys
out=pathlib.Path(sys.argv[1])
for d in m.distributions():
 target=out/(d.metadata['Name']+'-'+d.version)
 for f in d.files or []:
  if any(x in str(f).lower() for x in ['license','copying','notice','copyright']):
   source=pathlib.Path(d.locate_file(f))
   if source.is_file():
    dest=target/str(f).replace('../','parent/');dest.parent.mkdir(parents=True,exist_ok=True);shutil.copy2(source,dest)
'''
run([python,'-c',collector,licenses])
psf='import builtins,pathlib,shutil,sys; p=next(pathlib.Path(x) for x in builtins.license._Printer__filenames if pathlib.Path(x).is_absolute() and pathlib.Path(x).is_file()); shutil.copy2(p,pathlib.Path(sys.argv[1])/"Python-PSF-LICENSE.txt")'
run([python,'-c',psf,licenses])
for name,bundle,*_ in recipes:run([dist/bundle/'Contents/MacOS'/name,'--version'])
(dist/'00 Build manifest.json').write_text(json.dumps({'streamlink':'8.6.2','pyinstaller':'6.22.3','yt-dlp':'2026.10.26','pythonBuilder':sys.version,'layout':'console EXE plus PyInstaller BUNDLE; stable Resources and Frameworks','sourceURLs':['https://github.com/streamlink/streamlink/tree/8.6.2','https://github.com/yt-dlp/yt-dlp/tree/2026.10.26'],'notarized':False},indent=2)+'\n')
print(dist)
