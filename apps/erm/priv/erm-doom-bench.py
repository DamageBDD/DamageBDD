#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Private ERM Games controller for DOOM Eternal on native Steam.
The UI exclusively owns stdin/stdout. A closed UI cancels future steps, never
kills the user's game. Only per-launch Vulkan and ECAI evidence counts.
"""
import select
from collections import deque
import argparse
import csv
import fcntl
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import stat
import statistics
import subprocess as sp
import sys
import tempfile
import time

APP = "782330"
HOME = Path.home()
DATA = Path(os.getenv("XDG_DATA_HOME") or HOME/".local/share")
STATE = Path(os.getenv("XDG_STATE_HOME") or HOME/".local/state")/"erm/ecai-vk"
RUNTIME = DATA/"erm/games/ecai-vk"
ERML = RUNTIME/"erm-ecai-launch"
MONITOR = RUNTIME/"erm-graphics"
CURRENT = STATE/f"current-{APP}.json"
RUNS = STATE/"doom-comparisons"
NAMES = {"doometernalx64v","doometernalx64vk","doometernalx64vk.exe"}
RTX = re.compile(r"(?:NVIDIA )?(?:GeForce )?RTX 3090",re.I)
F = ("triangles","tiles","entries","potential")
NS = 10**9
GAP = 5*NS
WAIT_EXIT = 7
DRIVER_KEYS = ("VK_DRIVER_FILES","VK_ICD_FILENAMES","VK_ADD_DRIVER_FILES","VK_LOADER_DRIVERS_SELECT",
    "VK_LOADER_DRIVERS_DISABLE","MESA_VK_DEVICE_SELECT","DRI_PRIME","LIBGL_ALWAYS_SOFTWARE",
    "GALLIUM_DRIVER","ECAI_VK_ACTIVE","ECAI_VK_TRACE","ERM_ECAI_GATE","ERM_PRESENT_DIR",
    "ERM_PRESENT_TOKEN","MANGOHUD","MANGOHUD_CONFIG","MANGOHUD_CONFIGFILE")
LABEL={"ecai":"ECAI Geometry CPU","rtx":"RTX 3090"}


def require(ok,msg):
    if not ok:
        raise ValueError(msg)


def private(path,create=False):
    if create:
        path.mkdir(parents=True,exist_ok=True,mode=0o700)
    st=path.lstat()
    require(path.is_absolute() and stat.S_ISDIR(st.st_mode) and st.st_uid==os.getuid()
            and not st.st_mode&0o077, "Expected a private directory owned by you at "+str(path))


def sha(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def jsonfile(path):
    with os.fdopen(os.open(path,os.O_RDONLY|os.O_NOFOLLOW|os.O_NONBLOCK),"rb") as f:
        s=os.fstat(f.fileno())
        require(stat.S_ISREG(s.st_mode) and s.st_uid==os.getuid() and s.st_size<=65536,
                "Invalid local evidence "+str(path))
        v=json.loads(f.read())
    require(isinstance(v,dict),"Expected a JSON object in "+path.name)
    return v


def save(path,obj):
    with tempfile.NamedTemporaryFile("w",dir=path.parent,delete=False) as out:
        json.dump(obj,out,indent=2,allow_nan=False)
        out.write("\n")
    os.replace(out.name,path)


def clean():
    return {k:v for k,v in os.environ.items() if k not in DRIVER_KEYS}



class Cancelled(Exception):
    pass


class Panel:
    """One line per complete view. Each button acknowledges one prompt only."""
    def __init__(self):
        self.serial=0
        self.pending=b""
        self.view=dict(phase="setup",status="",action="",prompt=0,renderer="Unverified",
                       fps="",comparison="",report="",mode="",verified=False)
        self.out=None
        self.last=0

    def show(self,**fields):
        now=time.monotonic()
        if now-self.last<1 and all(self.view[k]==v for k,v in fields.items()):
            return
        self.view.update(fields)
        wire=json.dumps(self.view,ensure_ascii=False,allow_nan=False).encode("utf-8")
        require(len(wire)<16000,"Oversized controller message")
        try:
            sys.stdout.buffer.write(wire+b"\n")
            sys.stdout.buffer.flush()
        except BrokenPipeError:
            raise Cancelled() from None
        self.last=now

    def control(self,delay=0,prompt=0):
        deadline=time.monotonic()+delay
        while True:
            if not select.select([0],[],[],max(0,deadline-time.monotonic()))[0]:
                return False
            chunk=os.read(0,512)
            if not chunk:
                raise Cancelled()
            self.pending+=chunk
            lines=self.pending.split(b"\n")
            self.pending=lines.pop()
            require(len(self.pending)<128,"Invalid controller input")
            if b"cancel" in lines:
                raise Cancelled()
            if prompt and ("ready %d"%prompt).encode() in lines:
                return True

    def ask(self,phase,status,action,obs=None):
        self.control()
        self.serial+=1
        self.show(phase=phase,status=status,action=action,prompt=self.serial)
        while True:
            if obs:
                obs.poll(check_input=False)
            if self.control(.2,self.serial):
                # Fullscreen games can stop presenting while ERM has focus.
                # Allow the countdown after prior verification. first() then
                # requires renewed evidence on the same device and process.
                break
            self.show()
        self.show(prompt=0,action="")

    def clear(self,phase,status,**other):
        self.show(phase=phase,status=status,prompt=0,action="",renderer="Unverified",
                  fps="",verified=False,**other)


ui=Panel()


def child(cmd,timeout,**opts):
    # Only wait on probes and ERM's handshake process. Steam and the game
    # have their own process groups and do not inherit this controller's pipes.
    ui.control()
    with sp.Popen(cmd,stdin=sp.DEVNULL,**opts) as proc:
        deadline=time.monotonic()+timeout
        try:
            while True:
                try:
                    stdout,stderr=proc.communicate(timeout=.25)
                    ui.control()
                    return proc.returncode,stdout,stderr
                except sp.TimeoutExpired:
                    ui.control()
                    ui.show()
                    require(time.monotonic()<deadline,"Timed out waiting for "+str(cmd[0]))
        finally:
            if proc.poll() is None:
                proc.kill()


def text(cmd,timeout=70,env=None):
    rc,out,err=child(cmd,timeout,env=clean() if env is None else env,
                     stdout=sp.PIPE,stderr=sp.PIPE,text=True,errors="replace")
    require(rc==0,str(cmd[0])+" failed. "+(err or out)[-900:])
    return out.strip()


def alert(message):
    if shutil.which("notify-send") and os.getenv("DBUS_SESSION_BUS_ADDRESS"):
        try:
            sp.run(["notify-send","-t","5000","ERM Games · DOOM Eternal",message],
                   stdin=sp.DEVNULL,stdout=sp.DEVNULL,stderr=sp.DEVNULL,timeout=2)
        except (OSError,sp.TimeoutExpired):
            pass


def fingerprint():
    return {f:sha(RUNTIME/f) for f in ("erm-ecai-launch","erm-graphics","ecai_icd.json",
                "libvk_ecai.so","live/erm_live.json","live/liberm_present.so")}


def check_host():
    require(shutil.which("steam"),"Native Linux Steam is required. Start Steam with Proton configured for DOOM Eternal.")
    require(shutil.which("vulkaninfo"),"Install the Arch vulkan-tools package first.")
    require(all(f.is_file() for f in (ERML,MONITOR,RUNTIME/"live/liberm_present.so")),
            "Install the ERM ecai-vk runtime with the live Vulkan observer first.")
    text([ERML,"--check"])
    state=json.loads(text([MONITOR,"status"],timeout=8))
    require(state.get("running") is False,"Wait for the ERM offscreen benchmark to finish.")
    env=clean()
    env.update(LC_ALL="C",VK_LOADER_DRIVERS_SELECT="nvidia_icd*")
    for key in ("DISPLAY","WAYLAND_DISPLAY"):
        env.pop(key,None)
    info=text(["vulkaninfo","--summary"],env=env)
    names=re.findall(r"(?m)^\s*deviceName\s*=\s*(.+?)\s*$",info)
    require(any(RTX.fullmatch(x) for x in names),"No RTX 3090 in NVIDIA Vulkan probe. Devices "+repr(names))
    return text([ERML,"--print-option",APP]),fingerprint()


def game_name(s):
    return str(s).replace("\\","/").rsplit("/",1)[-1].lower() in NAMES


def game_processes():
    found=[]
    for d in Path("/proc").iterdir():
        if not d.name.isdigit():
            continue
        try:
            if d.stat().st_uid!=os.getuid():
                continue
            comm=(d/"comm").read_text(errors="replace").strip()
            arg=(d/"cmdline").read_bytes().split(b"\0",1)[0].decode(errors="replace")
            if not (game_name(comm) or game_name(arg)):
                continue
            fields=(d/"stat").read_text().rsplit(")",1)[1].split()
            if fields[0]!="Z":
                found.append((int(d.name),int(fields[19])))
        except (OSError,ValueError,IndexError,UnicodeError):
            continue
    return found


def same_process_alive(identity):
    if identity is None:
        return False
    pid,ticks=identity
    try:
        fields=(Path("/proc")/str(pid)/"stat").read_bytes().rsplit(b")",1)[1].split()
    except (FileNotFoundError,ProcessLookupError):
        return False
    return int(fields[19])==ticks and fields[0] not in (b"Z",b"X")


def current():
    return jsonfile(CURRENT) if CURRENT.exists() else {}


def launch(mode,out):
    require(not game_processes(),"Close the existing DOOM Eternal game first.")
    old=current().get("token")
    started=time.time_ns()
    command=[shutil.which("steam"),"-silent","-applaunch",APP]
    log=out/(mode+"-launcher.log")
    ui.clear("launching","Launching "+LABEL[mode]+" via Steam. Waiting for the game hook.",mode=mode)
    ui.control()
    with log.open("wb") as stream:
        if mode=="ecai":
            # The exact native ECAI route used by the ERM Games 782330 card.
            env=clean()
            env["ERM_ECAI_TIMEOUT"]="100"
            rc,_,_=child([ERML,"--steam",APP,"--",*command],235,env=env,
                          stdout=stream,stderr=sp.STDOUT)
            require(rc==0,"ERM launch failed. "+log.read_text(errors="replace")[-900:])
        else:
            # ERM Play leaves Steam's own Vulkan selection intact. Require RTX
            # from the game's queue before accepting a single sample.
            sp.Popen(command,env=clean(),stdin=sp.DEVNULL,stdout=stream,stderr=sp.STDOUT,
                     start_new_session=True)
    until=time.monotonic()+100
    while time.monotonic()<until:
        meta=current()
        if meta.get("token")!=old and meta.get("created_ns",0)>=started and meta.get("phase")=="hook":
            require(meta["app"]==APP and meta["requested"]==("ecai" if mode=="ecai" else "normal")
                    and re.fullmatch("game-[a-z0-9_]{8}",meta["folder"])
                    and re.fullmatch("[0-9a-f]{32}",meta["token"]),"Mismatched Steam hook request.")
            private(STATE/meta["folder"])
            require(jsonfile(STATE/meta["folder"]/"launch.json")==meta,"Hook metadata changed.")
            save(out/(mode+"-launch.json"),meta)
            ui.show(phase="checking",status="Waiting for DOOM Eternal to present on "+LABEL[mode]+".")
            return meta
        ui.control(.25)
        ui.show()
    raise ValueError("No new DOOM Steam hook. Check the per-game launch option and native Steam.")


def integer(v,minimum=0):
    return type(v) is int and minimum<=v<2**64


def glabel(mode,r):
    if mode=="ecai":
        return (r["device"],r["vendor_id"],r["device_type"])==("ECAI Geometry CPU",6880,4)
    return r["vendor_id"]==0x10de and r["device_type"]==2 and RTX.fullmatch(r["device"])


def trace_at(path,snap):
    # The ICD writes immediately before the successful present returns to the
    # Vulkan layer. Correlate the last matching event at that snapshot, by PID.
    if not path.exists():
        return None
    with os.fdopen(os.open(path,os.O_RDONLY|os.O_NOFOLLOW|os.O_NONBLOCK),"rb") as f:
        s=os.fstat(f.fileno())
        require(stat.S_ISREG(s.st_mode) and s.st_uid==os.getuid() and not s.st_mode&0o077,
                "Invalid native trace file")
        start=max(0,s.st_size-262144)
        f.seek(start)
        if start:
            f.readline(4096)
        data=f.read(262144)
    for line in reversed(data.split(b"\n")[:-1]):
        t=json.loads(line)
        if t.get("pid")!=snap["pid"]:
            continue
        require(t["event"]=="present" and t["driver"]=="ECAI Geometry"
                and all(integer(t[k],1) for k in ("time_ns","present","width","height"))
                and all(integer(t[k]) for k in F) and t["entries"]<=t["potential"],
                "Invalid ECAI presentation counters")
        delta=snap["time_ns"]-t["time_ns"]
        if delta<0:
            continue
        if delta>NS:
            return None
        return {k:t[k] for k in (*F,"time_ns","present","width","height")}
    return None



def identity(r):
    return (r["pid"],r["start_ticks"],r["source"],r["device"])


def counter(r):
    return [r["presents"]]+([r["geometry"][k] for k in (*F,"present")] if "geometry" in r else [])


def advanced(a,b):
    return (identity(a)==identity(b) and 0<b["time_ns"]-a["time_ns"]<=GAP
            and all(y>x for x,y in zip(counter(a),counter(b))))


class Observer:
    def __init__(self,mode,meta,output):
        self.mode=mode
        self.meta=meta
        self.folder=STATE/meta["folder"]
        self.output=output
        self.identity=None
        self.captured=None
        self.offset=time.time_ns()-time.monotonic_ns()
        self.last_seen=None
        self.history=deque(maxlen=32)

    def poll(self,check_input=True):
        if check_input:
            ui.control()
        r=self.snapshot()
        now=time.time_ns()
        # A small rolling interval approximates live throughput. The final
        # medians use the longer, separately validated measurement windows.
        if not r or now-r["time_ns"]>2*NS:
            self.history.clear()
            ui.show(verified=False,renderer="Waiting for fresh DOOM frames",fps="")
            return None
        history=self.history
        if history and identity(history[-1])!=identity(r):
            history.clear()
        if history and history[-1]["time_ns"]!=r["time_ns"]:
            require(r["time_ns"]>history[-1]["time_ns"] and
                    all(y>=x for x,y in zip(counter(history[-1]),counter(r))),
                    "Presentation or geometry counter regressed.")
        if not history or r["time_ns"]!=history[-1]["time_ns"]:
            history.append(r)
        while len(history)>2 and r["time_ns"]-history[1]["time_ns"]>=1.5*NS:
            history.popleft()
        a=history[0]
        if advanced(a,r):
            self.identity=identity(r)
            fps=(r["presents"]-a["presents"])*NS/(r["time_ns"]-a["time_ns"])
            ui.show(verified=True,renderer="Verified · "+r["device"]+" · PID "+str(r["pid"])+
                    (" · native geometry" if self.mode=="ecai" else " · NVIDIA Vulkan"),
                    fps="%.1f FPS"%fps)
        else:
            ui.show(verified=False,renderer="Checking "+r["device"]+" activity",fps="")
        return r

    def snapshot(self):
        require(current()==self.meta and jsonfile(self.folder/"launch.json")==self.meta,
                "Another Steam launch replaced the active evidence.")
        rows=[]
        for f in self.folder.glob("vk-*.json"):
            r=jsonfile(f)
            if not any(game_name(r.get(k)) for k in ("process","exe","argv0")):
                continue
            require(r["token"]==self.meta["token"] and
                    all(integer(r[k],1) for k in ("time_ns","pid","presents","start_ticks"))
                    and re.fullmatch(r"vk-%d-[0-9]+\.json"%r["pid"],f.name)
                    and r["time_ns"]>=self.meta["created_ns"],"Invalid Vulkan device snapshot.")
            require(glabel(self.mode,r),"WRONG RENDERER. Requested "+LABEL[self.mode]+
                    ", observed "+str(r["device"])+" on DOOM PID "+str(r["pid"]))
            rows.append(dict(r,source=f.name))
        if not rows:
            require(self.identity is None,"Lost the game presentation records.")
            return None
        now=time.time_ns()
        require(abs((now-time.monotonic_ns())-self.offset)<NS//4,"Clock changed during measurement.")
        require(len({(r["pid"],r["start_ticks"]) for r in rows})==1,"Multiple DOOM processes presented.")
        valid=[r for r in rows if now-r["time_ns"]<=GAP and r["presents"]>=2]
        if not valid:
            return None
        if len(valid)>1 and self.identity is None:
            return None
        require(len(valid)==1,"Mixed presenting devices or contexts.")
        r=valid[0]
        require(r["time_ns"]<=now,"Observer timestamp is in the future.")
        key=(r["pid"],r["start_ticks"],r["source"],r["device"])
        require(self.identity is None or self.identity==key,"DOOM device or process changed during capture.")
        if self.last_seen and (self.last_seen["source"],self.last_seen["time_ns"])==(r["source"],r["time_ns"]):
            return self.last_seen
        if self.mode=="ecai":
            trace=trace_at(self.folder/"present.jsonl",r)
            if trace is None or trace["time_ns"]<self.meta["created_ns"]:
                return None
            r["geometry"]=trace
        self.last_seen=r
        if self.output:
            self.output.write(json.dumps(r,separators=(",",":"))+"\n")
            self.output.flush()
        return r


    def wait_ready(self,timeout):
        until=time.monotonic()+timeout
        checked=0
        last_live=None
        while time.monotonic()<until:
            r=self.poll()
            if r and ui.view["verified"]:
                return r
            now=time.monotonic()
            if now-checked>=2:
                checked=now
                if game_processes():
                    last_live=now
                if last_live and now-last_live>12:
                    raise ValueError("DOOM closed before verified "+LABEL[self.mode]+" frames arrived. Check the game logs.")
                ui.show(status="Waiting for DOOM on "+LABEL[self.mode]+" · up to %d s"%max(1,until-now))
            ui.control(.15)
        raise ValueError("No verified "+LABEL[self.mode]+" frames within the timeout. Check the game and observer.")

    def first(self,timeout=40):
        after=time.time_ns()
        deadline=time.monotonic()+timeout
        while time.monotonic()<deadline:
            r=self.poll()
            if r and ui.view["verified"] and r["time_ns"]>=after:
                self.captured=r
                return r
            ui.control(.1)
        raise ValueError("No fresh verified DOOM presentation after the countdown.")

    def advance(self):
        a=self.captured
        while True:
            r=self.poll()
            if r and r["time_ns"]!=a["time_ns"]:
                require(0<r["time_ns"]-a["time_ns"]<=GAP and r["presents"]>a["presents"],
                        "Counter reset or gap over five seconds. No valid comparison.")
                if self.mode=="ecai":
                    g,h=a["geometry"],r["geometry"]
                    require(all(h[k]>=g[k] for k in F) and h["present"]>g["present"] and
                            h["time_ns"]>g["time_ns"],"Nonmonotonic geometry trace.")
                    require((h["width"],h["height"])==(g["width"],g["height"]),"ECAI swapchain size changed.")
                    require(abs((r["presents"]-a["presents"])-(h["present"]-g["present"]))<=1,
                            "Driver and observer present counts disagree.")
                self.captured=r
                return r
            require(time.time_ns()-a["time_ns"]<=GAP,"No DOOM frames for five seconds.")
            ui.control(.10)


def window(observer,first,index,seconds,total):
    a=b=first
    samples=1
    largest=0
    geom_changed=first["time_ns"]
    while (b["time_ns"]-first["time_ns"]) < seconds*NS:
        a,b=b,observer.advance()
        samples+=1
        largest=max(largest,b["time_ns"]-a["time_ns"])
        dt=(b["time_ns"]-first["time_ns"])/NS
        if observer.mode=="ecai":
            require(b["time_ns"]-geom_changed<=GAP,"Presenting without continued ECAI geometry work.")
            if all(b["geometry"][k]>a["geometry"][k] for k in F):
                geom_changed=b["time_ns"]
        ui.show(status="%s  ·  Window %d/%d  ·  %d / %d s"%(LABEL[observer.mode],index,total,min(int(dt),seconds),seconds))
    count=b["presents"]-first["presents"]
    require(samples>=3 and count>1,"Not enough successful presentations for a time window.")
    result=dict(window=index,start_ns=first["time_ns"],end_ns=b["time_ns"],seconds=dt,
                presented=count,snapshots=samples,max_observation_gap_s=largest/NS,
                fps=count/dt,mean_present_interval_ms=dt*1000/count)
    if observer.mode=="ecai":
        g,h=first["geometry"],b["geometry"]
        result["geometry_delta"]={k:h[k]-g[k] for k in F}
        result["native_presents"]=h["present"]-g["present"]
        require(all(x>0 for x in result["geometry_delta"].values()),"No verified ECAI geometry work.")
        require(abs(result["native_presents"]-count)<=max(1,count*.01),"ECAI presentation count mismatch.")
        result["swapchain"]=[h["width"],h["height"]]
    return result,b


def live_pid(s):
    # Only treat a Linux PID as authoritative if it matches the start time.
    # Steam's PID namespace may differ from that of the caller.
    ids=game_processes()
    matching=[v for v in ids if v[1]==s["start_ticks"]]
    if (s["pid"],s["start_ticks"]) in matching:
        return (s["pid"],s["start_ticks"])
    return matching[0] if len(matching)==1 else None



def exit_wait(pid,observer):
    msg="ECAI recorded. Quit DOOM normally. ERM starts the RTX run after exit."
    ui.clear("switch",msg)
    alert(msg)
    if not pid:
        ui.ask("switch",msg+" Wait for Play in Steam before confirming.","Game closed")
    until=time.monotonic()+1200
    quiet=None
    while time.monotonic()<until:
        latest=observer.snapshot()
        now=time.monotonic()
        if same_process_alive(pid) or game_processes() or latest:
            quiet=None
        elif quiet is None:
            quiet=now
        elif now-quiet>=WAIT_EXIT:
            ui.control()
            return
        ui.control(.4)
        ui.show()
    raise ValueError("Timed out waiting for game exit. No second game was started.")


def measure(mode,args,out,baseline):
    require(fingerprint()==baseline,"Runtime changed before launch.")
    meta=launch(mode,out)
    with (out/(mode+"-samples.jsonl")).open("x") as sink:
        obs=Observer(mode,meta,sink)
        observed=obs.wait_ready(args.timeout)
        pid=live_pid(observed)
        alert(LABEL[mode]+" verified. Warm up in a campaign level, then select Start capture in ERM Games.")
        windows=[]
        for i in range(1,args.windows+1):
            if i==1 or args.replays:
                ui.ask("ready","Load the same save, route, preset, resolution and frame cap. Warm up before recording.",
                       "Start capture",obs)
                end=time.monotonic()+args.countdown
                while time.monotonic()<end:
                    obs.poll(check_input=False)
                    ui.show(phase="countdown",status="Switch back to DOOM. Capture starts in %d s."%
                            max(1,int(end-time.monotonic()+.999)))
                    ui.control(.2)
                ui.show(phase="recording",status="Waiting for fresh verified frames…")
                first=obs.first()
                pid=pid or live_pid(first)
            result,first=window(obs,first,i,args.seconds,args.windows)
            windows.append(result)
            save(out/(mode+"-windows.json"),dict(mode=mode,windows=windows))
        obs.poll()
        require(fingerprint()==baseline,"Runtime changed during the test.")
        if mode=="ecai":
            require(len({tuple(w["swapchain"]) for w in windows})==1,"ECAI window dimensions changed.")
        summary=dict(device=first["device"],vendor_id=first["vendor_id"],device_type=first["device_type"],
            pid=first["pid"],start_ticks=first["start_ticks"],source=first["source"],folder=str(obs.folder),
            median_fps=statistics.median(w["fps"] for w in windows),
            overall_fps=sum(w["presented"] for w in windows)/sum(w["seconds"] for w in windows),windows=windows)
        save(out/(mode+".json"),summary)
        if mode=="ecai":
            ui.show(comparison="ECAI %.2f median FPS  ·  RTX 3090 pending"%summary["median_fps"])
            exit_wait(pid,obs)
        else:
            alert("RTX 3090 capture complete. You can quit DOOM normally.")
        return summary


def paired(out,ecai,rtx,baseline,args):
    require(fingerprint()==baseline,"The runtime changed between tests.")
    require(ecai["folder"]!=rtx["folder"] and ecai["windows"][-1]["end_ns"]<rtx["windows"][0]["start_ns"],
            "Overlapping or identical launch evidence.")
    ratio=ecai["median_fps"]/rtx["median_fps"]
    with (out/"windows.csv").open("x",newline="") as f:
        w=csv.writer(f)
        w.writerow(["mode","device","window","seconds","successful_present_delta","fps","mean_present_interval_ms"])
        for mode,side in (("ecai",ecai),("rtx",rtx)):
            for run in side["windows"]:
                w.writerow([mode,side["device"],run["window"],run["seconds"],run["presented"],
                            run["fps"],run["mean_present_interval_ms"]])
    report=dict(app=APP,game="DOOM Eternal",status="verified presentation",ecai=ecai,rtx=rtx,
                ecai_over_rtx_fps=ratio,rtx_over_ecai_fps=1/ratio,ecai_vs_rtx_pct=(ratio-1)*100,
                method="Median of window FPS. Each window uses the difference in cumulative successful or suboptimal Vulkan presents divided by the measured interval.",
                windows="manually restarted replays" if args.replays else "consecutive windows per renderer",
                target_seconds=args.seconds,window_count=args.windows,
                scope="DOOM presentation plus ECAI geometry evidence. No direct display FPS, per-frame p99, scene or settings verification. Observer and ECAI tracing add overhead.",
                runtime_sha256=baseline,script_sha256=sha(Path(__file__)),
                samples_sha256={mode:sha(out/(mode+"-samples.jsonl")) for mode in LABEL})
    save(out/"report.json",report)

    save(RUNS/"latest.json",dict(run=out.name,sha256=sha(out/"report.json")))
    return report


def message(report):
    return ("Median FPS   ·   ECAI %.2f   |   RTX 3090 %.2f   |   ECAI vs RTX %+.2f%%"%
           (report["ecai"]["median_fps"],report["rtx"]["median_fps"],report["ecai_vs_rtx_pct"]))


def snapshot():
    # Augment normal ERM polling. Timings are paired across polls by the UI.
    # A missing or stale counter must never reuse an old FPS value.
    try:
        data=json.loads(sp.check_output([MONITOR,"status"],stdin=sp.DEVNULL,env=clean(),timeout=2))
        require(isinstance(data,dict) and isinstance(data.get("renderer"),str),"Invalid monitor response")
        data={k:data[k] for k in ("renderer","benchmark","report","running") if k in data}
    except (ValueError,OSError,sp.SubprocessError):
        data=dict(renderer="Unknown",running=True,report="",
                  benchmark="Invalid monitor response. Install or check the ecai-vk graphics tools.")
    errors=(ValueError,KeyError,IndexError,TypeError,OSError)
    try:
        private(STATE)
        meta=current()
        require(meta["app"]==APP and meta["phase"]=="hook" and meta["requested"] in ("normal","ecai")
                and re.fullmatch("game-[a-z0-9_]{8}",meta["folder"])
                and re.fullmatch("[0-9a-f]{32}",meta["token"]),"No active Steam hook.")
        private(STATE/meta["folder"])
        mode="ecai" if meta["requested"]=="ecai" else "rtx"
        r=Observer(mode,meta,None).snapshot()
        if r and time.time_ns()-r["time_ns"]<=2*NS and data["renderer"].endswith(" | PID "+str(r["pid"])):
            key=hashlib.sha256(repr((meta["token"],identity(r))).encode()).hexdigest()
            data["counter"]=[key,r["time_ns"],counter(r)]
    except errors:
        pass
    try:
        private(RUNS)
        last=jsonfile(RUNS/"latest.json")
        require(re.fullmatch("run-[a-z0-9_]{8}",last["run"]),"Invalid report location")
        path=RUNS/last["run"]/"report.json"
        private(path.parent)
        old=jsonfile(path)
        require(old["app"]==APP and old["status"]=="verified presentation" and
                sha(path)==last["sha256"],"Report has changed")
        data.update(previous=message(old),previous_path=str(path))
    except errors:
        pass
    try:
        os.write(1,json.dumps(data,allow_nan=False).encode()+b"\n")
    except BrokenPipeError:
        pass  # ERM closed or replaced its read-only status request.


def run(args,out):
    require(not game_processes(),"Quit DOOM Eternal before starting.")
    option,baseline=check_host()
    require(option==args.option or args.option is None,
            "Steam hook differs from this card. Check the ERM data directory and scan again.")
    ui.ask("setup","Set the copied option in Steam → Properties → Launch Options.  %d × %d s per renderer.  Keep identical game settings."%
           (args.windows,args.seconds),"Launch ECAI")
    save(out/"session.json",dict(created_ns=time.time_ns(),config=vars(args),runtime_sha256=baseline))
    ecai=measure("ecai",args,out,baseline)
    rtx=measure("rtx",args,out,baseline)
    ui.control()
    report=paired(out,ecai,rtx,baseline,args)
    ui.show(phase="done",prompt=0,action="",verified=False,renderer="Both runs verified",fps="",
            status="Complete  ·  %d × %d s per renderer  ·  You can quit DOOM normally."%
            (args.windows,args.seconds),comparison=message(report),report=str(out/"report.json"))


def main():
    p=argparse.ArgumentParser(description=__doc__)
    p.add_argument("--ui",action="store_true")
    p.add_argument("--snapshot",action="store_true")
    p.add_argument("--option",help="Require the same Steam option as the selected game card")
    p.add_argument("--seconds",type=int,default=60,help="minimum seconds per measurement window (5 to 600)")
    p.add_argument("--windows",type=int,default=3,help="number of windows on each renderer (1 to 10)")
    p.add_argument("--countdown",type=int,default=10,help="seconds to refocus after confirming the scene (1 to 90)")
    p.add_argument("--timeout",type=int,default=300,help="seconds to wait for confirmed DOOM frames (10 to 1800)")
    p.add_argument("--replays",action="store_true",help="wait for ready confirmation before each window")
    args=p.parse_args()
    if not (5<=args.seconds<=600 and 1<=args.windows<=10 and 1<=args.countdown<=90 and 10<=args.timeout<=1800):
        p.error("Timing or window count outside the allowed range. See --help.")
    os.umask(0o077)
    require(sys.platform=="linux" and os.geteuid()!=0,"Run as your normal Linux desktop user.")
    require(STATE.is_absolute() and RUNTIME.is_absolute(),"Use absolute XDG paths.")
    if args.snapshot:
        return snapshot()
    require(args.ui,"Use the Benchmark button in ERM Games.")
    ui.show(status="Checking Steam, the Vulkan observer and both drivers…")
    private(STATE,True)
    private(RUNS,True)
    with (RUNS/"active.lock").open("a") as lock:
        try:
            fcntl.flock(lock,fcntl.LOCK_EX|fcntl.LOCK_NB)
        except BlockingIOError:
            raise ValueError("Another DOOM benchmark is already active.") from None

        ui.out=Path(tempfile.mkdtemp(prefix="run-",dir=RUNS))
        run(args,ui.out)


if __name__=="__main__":
    try:
        main()
    except (Exception,KeyboardInterrupt) as exc:
        stopped=isinstance(exc,(Cancelled,KeyboardInterrupt))
        reason="Cancelled. Close any running game normally." if stopped else str(exc) or type(exc).__name__
        reason=" ".join(reason.replace("\x00","").split())[:700]
        evidence=""
        if ui.out:
            try:
                path=ui.out/"stopped.json"
                save(path,dict(status="incomplete",reason=reason))
                evidence=str(path)
            except OSError:
                pass
        try:
            ui.clear("cancelled" if stopped else "failed",reason,comparison="",report=evidence)
        except Cancelled:
            pass
        sys.exit(2 if stopped else 1)
