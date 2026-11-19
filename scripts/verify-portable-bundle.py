#!/usr/bin/env python3
"""Read back a moved developer bundle with bundled-only tools and hidden SPM assets."""
import argparse,hashlib,importlib.util,json,os,pathlib,plistlib,re,subprocess,sys
sys.dont_write_bytecode=True
p=argparse.ArgumentParser();p.add_argument('--app',type=pathlib.Path,required=True);p.add_argument('--output',type=pathlib.Path,required=True)
p.add_argument('--skip-import-check',action='store_true',help='skip the system-import check of the executable and libmpv (it reads the SDK headers and takes one to several minutes, longer on a loaded machine)')
p.add_argument('--sdk',type=pathlib.Path,help='SDK for the import check (default: xcrun --show-sdk-path)')
a=p.parse_args();app=a.app.resolve();out=a.output.resolve();out.mkdir(parents=True,exist_ok=True)
root=pathlib.Path(__file__).resolve().parent.parent
_spec=importlib.util.spec_from_file_location('flayer_macho_audit',root/'scripts'/'macho_audit.py');audit=importlib.util.module_from_spec(_spec);_spec.loader.exec_module(audit)
_spec2=importlib.util.spec_from_file_location('flayer_release_records',root/'scripts'/'flayer_release_records.py');records=importlib.util.module_from_spec(_spec2);_spec2.loader.exec_module(records)
source_catalog=json.loads((root/'Sources/Flayer/Resources/CommandCatalog/commands.json').read_text())
expected_catalog_count=len(source_catalog['commands'])
renamed=[]
env=os.environ.copy();env.update(PATH='/usr/bin:/bin',FLAYER_BUNDLED_DEPENDENCIES_ONLY='1',DYLD_PRINT_LIBRARIES='1')
try:
 for config in ['debug','release']:
  source=(root/'.build'/config/'Flayer_Flayer.bundle').resolve()
  hidden=source.with_name(source.name+'.portable-check-hidden')
  if hidden.exists():raise RuntimeError('Previous hidden resource exists; inspect before retrying.')
  if source.exists():source.rename(hidden);renamed.append((source,hidden))
 result=subprocess.run([str(app/'Contents/MacOS/Flayer'),'backend','capabilities'],env=env,capture_output=True,timeout=90)
 (out/'01 capabilities.json').write_bytes(result.stdout);(out/'02 dyld.log').write_bytes(result.stderr)
 if result.returncode:raise RuntimeError('Packaged capabilities failed; inspect bounded local diagnostics.')
 data=json.loads(result.stdout)
 assert data['resources']['commandCatalogCount']==expected_catalog_count and data['resources']['shaderProbePresent']
 assert data['nativeBackend']['available'] and data['nativeBackend']['library'].startswith(str(app/'Contents/Frameworks'))
 log=result.stderr.decode(errors='replace')
 assert '/opt/homebrew/' not in log and '/usr/local/' not in log
 # every library dyld loaded is a system library or a file of the bundle
 loaded=[m.group(1) for m in re.finditer(r'(/\S+\.(?:dylib|so)|/\S+)\s*$',log,re.M)]
 outside=sorted({x for x in loaded if x.startswith('/') and not x.startswith(('/System/','/usr/lib/','/Library/Apple/','/private/preboot/','/System/Volumes/')) and not x.startswith(str(app)) and x.endswith(('.dylib','.so'))})
 assert not outside,'libraries loaded from outside the bundle and the system: '+', '.join(outside[:5])
 # minimum macOS and architecture of every Mach-O file, against the claim in Info.plist and the dependency manifest
 claim=plistlib.loads((app/'Contents/Info.plist').read_bytes())['LSMinimumSystemVersion']
 manifest_claim=json.loads((app/'Contents/Resources/01 Dependency manifest.json').read_text())['minimumMacOS']
 assert claim==manifest_claim,'Info.plist says macOS %s, the dependency manifest says %s'%(claim,manifest_claim)
 inventory=audit.inventory(app);problems=audit.check_inventory(inventory,claim)
 minimum_report={'claim':claim,'files':len(inventory),'byMinimumAndArchitecture':audit.summarise(inventory),'highestMinimum':audit.highest_minimum(inventory),'problems':problems}
 (out/'04 minimum-os.json').write_text(json.dumps(minimum_report,ensure_ascii=False,indent=2)+'\n')
 assert not problems,'Mach-O files outside the claim (macOS %s, arm64): '%claim+'; '.join(problems[:10])
 import_report=None
 if not a.skip_import_check:
  reports,import_problems=audit.check_binaries([app/'Contents/MacOS/Flayer',app/'Contents/Frameworks/libmpv.2.dylib'],claim,a.sdk)
  import_report={'claim':claim,'reports':reports,'problems':import_problems}
  (out/'05 system-imports.json').write_text(json.dumps(import_report,ensure_ascii=False,indent=2)+'\n')
  assert not import_problems,'strong imports of APIs newer than macOS %s: '%claim+'; '.join(import_problems[:10])
 paths=[x['executable'] for x in data.get('dependencies',[]) if x.get('available') and x.get('executable')]
 dependency_manifest=json.loads((app/'Contents/Resources/01 Dependency manifest.json').read_text())
 library_hashes=dependency_manifest.get('bundledLibrarySHA256',{})
 assert library_hashes, 'Dependency manifest must contain hashes after native library signing'
 for name,expected_hash in library_hashes.items():
  assert pathlib.Path(name).name==name
  assert hashlib.sha256((app/'Contents/Frameworks'/name).read_bytes()).hexdigest()==expected_hash
 # the FFmpeg of the bundle is the one the project built (not a Homebrew bottle), with the surround filter, and the surround data file is the recorded one
 record=json.loads((root/'third_party/homebrew-formulae.json').read_text())
 source_built=record.get('sourceBuilt',{}).get('ffmpeg')
 assert source_built,'third_party/homebrew-formulae.json has no source-built ffmpeg'
 component=[c for c in dependency_manifest['components'] if c['name']=='ffmpeg']
 assert len(component)==1,'the dependency manifest must list ffmpeg once'
 component_problems=records.bundle_ffmpeg_problems(component[0],source_built)
 assert not component_problems,'; '.join(component_problems)
 filters=subprocess.run([str(app/'Contents/Helpers/ffmpeg'),'-hide_banner','-filters'],env=env,capture_output=True,timeout=90)
 assert filters.returncode==0,'the packaged ffmpeg -filters failed'
 # the record can add to the required filters but never remove sofalizer (records.REQUIRED_FILTERS)
 required_filters=records.required_filters(source_built)
 filter_problems=records.missing_filters(filters.stdout.decode(errors='replace'),required_filters)
 assert not filter_problems,'; '.join(filter_problems)
 # whisper-cli: the helper is expected whenever the dependency manifest lists it (and always in a release); it is the project's static build, linked to the system only
 whisper_listed='whisper-cli' in dependency_manifest.get('helpers',[])
 assert whisper_listed or dependency_manifest.get('developmentBuild'),'a release lists whisper-cli among its helpers; this manifest does not'
 whisper_report=None
 if whisper_listed:
  _spec3=importlib.util.spec_from_file_location('flayer_build_whisper',root/'scripts'/'build-whisper-cli.py');whisper_module=importlib.util.module_from_spec(_spec3);_spec3.loader.exec_module(whisper_module)
  whisper_file=app/'Contents/Helpers/whisper-cli'
  assert whisper_file.is_file() and os.access(whisper_file,os.X_OK),'the dependency manifest lists whisper-cli but the bundle has no executable Contents/Helpers/whisper-cli'
  whisper_components=[c for c in dependency_manifest['components'] if c['name']=='whisper.cpp (whisper-cli)']
  assert len(whisper_components)==1 and dependency_manifest.get('nativeWhisper'),'the dependency manifest must list whisper.cpp once and carry its provenance (nativeWhisper)'
  assert (app/'Contents/Resources/Licenses/WhisperCLI/LICENSE').is_file(),'the bundle has no WhisperCLI/LICENSE'
  whisper_load=whisper_module.check_load_paths(audit.parse_load_commands(subprocess.run(['otool','-l',str(whisper_file)],capture_output=True,text=True,check=True).stdout))
  assert not whisper_load,'; '.join(whisper_load)
  whisper_run=subprocess.run([str(whisper_file),'--version'],env=env,capture_output=True,text=True,timeout=90)
  whisper_problems=whisper_module.check_reported_version(whisper_run.stdout+whisper_run.stderr,whisper_run.returncode,whisper_components[0]['version'])
  assert not whisper_problems,'; '.join(whisper_problems)
  whisper_report={'version':whisper_components[0]['version'],'reported':(whisper_run.stdout+whisper_run.stderr).strip(),'systemLibrariesOnly':True}
 audio_index=json.loads((root/'third_party/audio-data/index.json').read_text())
 surround=dependency_manifest.get('surroundData',[])
 assert surround and len(surround)==len(audio_index['files']),'the dependency manifest lists no surround data file'
 for entry in audio_index['files']:
  packaged=app/'Contents/Resources/AudioData'/pathlib.Path(entry['dest']).name
  assert packaged.is_file(),'the bundle has no '+str(packaged.relative_to(app))
  assert hashlib.sha256(packaged.read_bytes()).hexdigest()==entry['sha256'] and packaged.stat().st_size==entry['bytes'],'the packaged surround data differs from third_party/audio-data/index.json'
  assert any(x['sha256']==entry['sha256'] for x in surround),'the surround data file is not listed in the dependency manifest'
  assert (app/'Contents/Resources/Licenses/AudioData-SADIE-II'/entry['licenceFile']).is_file()
 # the finished bundle's licence texts: the data licence and attribution, the pinned libmysofa notices and the GPL text of ffmpeg, by content
 data_problems=records.audio_data_bundle_problems(audio_index,app/'Contents/Resources')
 assert not data_problems,'; '.join(data_problems)
 licence_index=json.loads((root/'third_party/licenses/index.json').read_text())
 licence_problems=records.bundle_licence_problems(licence_index,root/'third_party/licenses',app/'Contents/Resources/Licenses',{'ffmpeg':component[0]['version']},licence_index.get('requiredOwnFiles',{}))
 assert not licence_problems,'; '.join(licence_problems)
 report={'status':'passed','binarySHA256':hashlib.sha256((app/'Contents/MacOS/Flayer').read_bytes()).hexdigest(),
         'sourceResourceDirectoriesHidden':len(renamed),'commandCatalogCount':data['resources']['commandCatalogCount'],'expectedSourceCatalogCount':expected_catalog_count,'libmpvFromMovedBundle':True,
         'noHomebrewMachOLoads':True,'bundledOnlyMode':True,'newUserAccountTested':False,
         'minimumMacOS':minimum_report,'systemImports':{'checked':import_report is not None,'violations':(import_report or {}).get('problems')},
         'verifiedLibraryHashes':len(library_hashes),'ffmpegBuiltFromSource':True,'ffmpegHasRequiredFilters':required_filters,'surroundDataVerified':len(audio_index['files']),'whisperCLI':whisper_report,'nativeMPVProvenance':dependency_manifest.get('nativeMPV'),
         'tools':data['tools'],'nativeBackend':data['nativeBackend']}
 (out/'03 portable-check.json').write_text(json.dumps(report,ensure_ascii=False,indent=2)+'\n')
 print(json.dumps(report,ensure_ascii=False))
finally:
 for source,hidden in reversed(renamed):
  if source.exists():raise RuntimeError('Resource path was recreated concurrently; preserve both paths for inspection.')
  hidden.rename(source)
