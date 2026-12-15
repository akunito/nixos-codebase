# English subtitles generated from the audio (faster-whisper: large-v3-turbo for English audio, large-v3 to translate) for videos no provider has English subs for.
# Runs inside the whisper-subs image (system/app/whisper-subs.nix: CUDA via --device nvidia.com/gpu=all, --network none, HF offline);
# the unit holds the llama gaming lock so llama-server (21 GB) cannot load beside it on the 24 GB 3090.
# Output <base>.en.whisper.srt: the subtitle-check container's LANG regex counts it as English and its timing comes from the same audio.
# argv: [--lang es] [--limit SECONDS] [--novad] video...   or   [--novad] --list FILE (lines: lang<TAB>audio_index<TAB>path)
#   lang "en" = transcribe; any other code = translate to English; "auto" = let Whisper detect the language.
# Never overwrites an existing output; one bad file never stops the batch.
import re,json,os,subprocess,sys,tempfile,time
from faster_whisper import WhisperModel
a=sys.argv[1:];lang="es";limit=None;vad=True;items=None
while a and a[0].startswith("--"):
    if a[0]=="--lang": lang=a[1];a=a[2:]
    elif a[0]=="--limit": limit=a[1];a=a[2:]
    elif a[0]=="--novad": vad=False;a=a[1:]  # VAD dropped quiet / music-backed speech: one episode 28 cues vs 90 in the .es.srt (2026-11-12)
    elif a[0]=="--list":
        items=[l.rstrip("\n").split("\t") for l in open(a[1],encoding="utf-8") if l.strip()];a=a[2:]
    else: sys.exit("bad arg "+a[0])
if items is None: items=[[lang,None,v] for v in a]
# Whisper invents YouTube outros over credits/silence (no-VAD test episode, last cue, 2026-11-12)
HALL=re.compile(r"thank(s| you) for watching|see you (in the )?next (one|video|time)|please subscribe|subtitles? (by|created)|amara\.org",re.I)
# ffprobe reports ISO 639-2/B (fre, ger) as often as /T (fra, deu): accept both
ISO={"es":("spa",),"it":("ita",),"fr":("fra","fre"),"de":("deu","ger"),"ru":("rus",),"pt":("por",),"ja":("jpn",),"ko":("kor",),"en":("eng",),"zh":("zho","chi"),"hi":("hin",)}
def ts(x):
    ms=int(round(x*1000));return f"{ms//3600000:02d}:{ms//60000%60:02d}:{ms//1000%60:02d},{ms%1000:03d}"
# lang "en" (transcribe) runs large-v3-turbo: on a 30-min episode with official subs (.en.srt as reference) WER 0.107 vs
# large-v3's 0.108, 20.9 s vs 51.6 s on the 3090 (AINF-660, 2026-12-09). Translate stays large-v3: turbo was trained without
# translation data. Missing or unloadable turbo dir = large-v3 for everything.
# Fetched by hand (like large-v3): mobiuslabsgmbh/faster-whisper-large-v3-turbo, model.bin sha256 e76620f83d5f5b69efd3d87e3dc180c1bd21df9fbebacfd4335e5e1efcc018da.
TURBO="/models/faster-whisper-large-v3-turbo"
models={}
def get_model(task):
    if task=="transcribe" and TURBO not in models and os.path.isdir(TURBO):
        # A broken hand-fetched dir must not fail the batch: an err line + rc 0 moves the request to failed/ for good.
        try: models[TURBO]=WhisperModel(TURBO,device="cuda",compute_type="float16")
        except Exception as ex: models[TURBO]=None; print(json.dumps({"warn":f"turbo load failed, using large-v3: {type(ex).__name__}: {ex}"[:200]}),flush=True)
    if task=="transcribe" and models.get(TURBO): return TURBO,models[TURBO]
    if "large-v3" not in models: models["large-v3"]=WhisperModel("large-v3",device="cuda",compute_type="float16",download_root="/models")
    return "large-v3",models["large-v3"]
def one(lang,ai,v):
    out=v.rsplit(".",1)[0]+".en.whisper.srt"
    if os.environ.get("OUTDIR"): out=os.path.join(os.environ["OUTDIR"],os.path.basename(out))  # tests: keep partial (--limit) output out of the library
    if os.path.exists(out): print(json.dumps({"video":os.path.basename(v),"skip":"exists"}),flush=True);return
    st=json.loads(subprocess.run(["ffprobe","-v","error","-show_streams","-select_streams","a","-of","json",v],capture_output=True,text=True).stdout)["streams"]
    tag=lambda s:s.get("tags",{}).get("language","und")
    if ai is None or not str(ai).isdigit() or int(ai)>=len(st):
        ai=next((i for i,s in enumerate(st) if tag(s) in ISO.get(lang,())),next((i for i,s in enumerate(st) if s.get("disposition",{}).get("default")),0))
    ai=int(ai)
    with tempfile.TemporaryDirectory() as d:
        wav=os.path.join(d,"a.wav")
        cmd=["ffmpeg","-v","error","-i",v,"-map",f"0:a:{ai}","-ac","1","-ar","16000"]+(["-t",limit] if limit else [])+[wav]
        subprocess.run(cmd,check=True)
        task="transcribe" if lang=="en" else "translate"
        mname,m=get_model(task)   # before t0: wall_s stays decode-only, comparable with the 2026-11 numbers
        t0=time.time()
        segs,info=m.transcribe(wav,language=None if lang=="auto" else lang,task=task,
                                   beam_size=5,vad_filter=vad,condition_on_previous_text=False)
        cues=[]
        for s in segs:
            txt=s.text.strip()
            if txt and not HALL.search(txt): cues.append(f"{len(cues)+1}\n{ts(s.start)} --> {ts(s.end)}\n{txt}\n")
    if not cues: print(json.dumps({"video":os.path.basename(v),"err":"0 cues, nothing written"}),flush=True);return
    tmp=out+".part";open(tmp,"w",encoding="utf-8").write("\n".join(cues));os.replace(tmp,out)
    print(json.dumps({"video":os.path.basename(v),"lang":lang if lang!="auto" else "auto:"+info.language,"audio":f"a:{ai}:{tag(st[ai]) if st else '-'}",
                      "cues":len(cues),"audio_s":round(info.duration),"model":"turbo" if mname==TURBO else "large-v3","wall_s":round(time.time()-t0)}),flush=True)
for lang,ai,v in items:
    try: one(lang,ai,v)
    except Exception as ex: print(json.dumps({"video":os.path.basename(v),"err":f"{type(ex).__name__}: {ex}"[:200]}),flush=True)
