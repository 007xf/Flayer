#!/usr/bin/env python3
"""Synthetic, reproducible media fixtures. No proprietary media/downloads needed."""
import argparse, hashlib, json, pathlib, shutil, struct, subprocess, sys
p = argparse.ArgumentParser()
p.add_argument('--output', default='.build/regression-media')
p.add_argument('--ffmpeg', default=shutil.which('ffmpeg'))
p.add_argument('--ffprobe', default=shutil.which('ffprobe'))
p.add_argument('--full', action='store_true', help='also generate a 4K60 10-bit HEVC hardware-decoder fixture')
p.add_argument('--force', action='store_true')
a = p.parse_args()
if not a.ffmpeg or not a.ffprobe:
    sys.exit('ffmpeg and ffprobe are required; set --ffmpeg/--ffprobe explicitly.')
out = pathlib.Path(a.output).resolve()
out.mkdir(parents=True, exist_ok=True)
def run(args):
    r = subprocess.run([a.ffmpeg, '-hide_banner', '-loglevel', 'error', '-y', *args], capture_output=True)
    if r.returncode:
        sys.exit('Fixture generation failed: ' + r.stderr.decode(errors='replace')[-1500:])
def build(name, args):
    file = out / name
    if a.force or not file.exists():
        run([*args, str(file)])
    print(name, flush=True)
    return file
ass = out / '00 样式与特效.ass'
ass.write_text(r'''[Script Info]
ScriptType: v4.00+
PlayResX: 640
PlayResY: 360
[V4+ Styles]
Format: Name, Fontname, Fontsize, PrimaryColour, SecondaryColour, OutlineColour, BackColour, Bold, Italic, Underline, StrikeOut, ScaleX, ScaleY, Spacing, Angle, BorderStyle, Outline, Shadow, Alignment, MarginL, MarginR, MarginV, Encoding
Style: Default,Arial,30,&H00FFFFFF,&H000000FF,&H00000000,&H80000000,-1,0,0,0,100,100,0,0,1,2,1,2,20,20,24,1
Style: Accent,Arial,32,&H000000FF,&H0000FFFF,&H00000000,&H00000000,0,0,0,0,100,100,0,0,1,1,0,8,20,20,20,1
[Events]
Format: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text
Dialogue: 0,0:00:00.00,0:00:04.00,Default,,0,0,0,,Original {\b1}styled{\b0} subtitle, with comma.
Dialogue: 1,0:00:00.00,0:00:02.00,Accent,,0,0,0,,{\pos(320,70)\t(0,1500,\fscx120\c&H00FF00&)}Position and transform
Dialogue: 1,0:00:02.00,0:00:04.00,Accent,,0,0,0,,{\move(100,90,500,90)}Moving subtitle
Dialogue: 2,0:00:01.00,0:00:02.00,Default,,0,0,0,,{\k20}Ka{\k30}ra{\k50}oke
Dialogue: 2,0:00:02.00,0:00:03.00,Default,,0,0,0,,{\an7\pos(20,20)\p1}m 0 0 l 30 0 30 20 0 20{\p0}
''', encoding='utf-8')
metadata = out / '00 章节.ffmetadata'
metadata.write_text(';FFMETADATA1\ntitle=Flayer synthetic regression\n[CHAPTER]\nTIMEBASE=1/1000\nSTART=0\nEND=2000\ntitle=第一章\n[CHAPTER]\nTIMEBASE=1/1000\nSTART=2000\nEND=4000\ntitle=第二章\n', encoding='utf-8')
master = build('01 多音轨与章节.mkv', ['-f','lavfi','-i','testsrc2=s=640x360:r=30:d=4',
    '-f','lavfi','-i','sine=frequency=440:duration=4','-f','lavfi','-i','sine=frequency=880:duration=4',
    '-i',str(metadata),'-map','0:v','-map','1:a','-map','2:a','-map_metadata','3','-map_chapters','3',
    '-metadata:s:a:0','language=eng','-metadata:s:a:1','language=jpn',
    '-c:v','libx264','-preset','ultrafast','-c:a','aac','-shortest'])
build('02 HEVC 10bit.mkv', ['-f','lavfi','-i','testsrc2=s=640x360:r=30:d=4',
    '-pix_fmt','yuv420p10le','-c:v','libx265','-preset','ultrafast','-x265-params','log-level=error:pools=2'])
build('03 VP9.webm', ['-i',str(master),'-map','0:v','-an','-c:v','libvpx-vp9','-deadline','realtime','-cpu-used','8'])
build('04 AV1.mkv', ['-f','lavfi','-i','testsrc2=s=320x180:r=24:d=3',
    '-c:v','libsvtav1','-preset','12','-crf','40','-svtav1-params','lp=2'])
build('05 可变帧率.mkv', ['-i',str(master),'-map','0:v','-vf',"select='if(lt(t,2),1,not(mod(n,2)))'",'-fps_mode','vfr','-c:v','libx264','-preset','ultrafast'])
font = next((x for x in [pathlib.Path('/System/Library/Fonts/Supplemental/Arial.ttf'),pathlib.Path('/System/Library/Fonts/Helvetica.ttc')] if x.exists()), None)
font_args = ['-attach',str(font),'-metadata:s:t','mimetype=application/x-truetype-font'] if font else []
build('06 嵌入字体与ASS.mkv', ['-i',str(master),'-i',str(ass),'-map','0','-map','1:s','-c','copy',*font_args])
def segment(pts, kind, payload=b''):
    return b'PG'+struct.pack('>IIBH',pts,pts,kind,len(payload))+payload
# Valid synthetic PGS display set: white 32x16 bitmap, transparent background.
# It tests bitmap decoding; it is not an OCR/transcription fixture.
pgs = out / '00 位图字幕.sup'
pcs = struct.pack('>HHBHBBBB',640,360,0x10,1,0x80,0,0,1)+struct.pack('>HBBHH',0,0,0,304,300)
wds = struct.pack('>BBHHHH',1,0,304,300,32,16)
pds = bytes([0,0,0,16,128,128,0,1,235,128,128,255])
rle = (bytes([0,0xA0,1,0,0]))*16
object_data = struct.pack('>HH',32,16)+rle
ods = struct.pack('>HBB',0,0,0xC0)+len(object_data).to_bytes(3,'big')+object_data
clear = struct.pack('>HHBHBBBB',640,360,0x10,2,0,0,0,0)
pgs.write_bytes(segment(45000,0x16,pcs)+segment(45000,0x17,wds)+segment(45000,0x14,pds)+segment(45000,0x15,ods)+segment(45000,0x80)+segment(225000,0x16,clear)+segment(225000,0x80))
build('07 PGS位图字幕.mkv', ['-i',str(master),'-i',str(pgs),'-map','0','-map','1:s','-c','copy'])
(out/'08 损坏文件.mkv').write_bytes(master.read_bytes()[:48])
if a.full:
    build('09 4K60 HEVC10bit.mkv',['-f','lavfi','-i','testsrc2=s=3840x2160:r=60:d=10',
        '-pix_fmt','p010le','-c:v','hevc_videotoolbox','-profile:v','main10','-b:v','30M'])
manifest=[]
for file in sorted(out.iterdir()):
    if file.suffix not in ['.mkv','.webm']: continue
    probe=subprocess.run([a.ffprobe,'-v','error','-show_streams','-show_chapters','-show_format','-of','json',str(file)],capture_output=True)
    valid=probe.returncode==0
    if file.name.startswith('08 '):
        if valid: sys.exit('Corrupt fixture unexpectedly parsed as valid.')
    elif not valid: sys.exit('ffprobe failed for '+file.name+': '+probe.stderr.decode(errors='replace'))
    manifest.append({'name':file.name,'bytes':file.stat().st_size,'sha256':hashlib.sha256(file.read_bytes()).hexdigest(),
                     'expectedPlayable':not file.name.startswith('08 '),'probe':json.loads(probe.stdout) if valid else None})
(out/'10 回归样本清单.json').write_text(json.dumps(manifest,ensure_ascii=False,indent=2)+'\n',encoding='utf-8')
print('Verified synthetic samples:',len(manifest))
