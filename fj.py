import json
def sel(limit,cod):
    S=[3840,2560,2160,1920,1600,1440,1280,1200,1080,1024,960,854,720,640,576,540,480,426,360,320,240]
    f={'h':"[vcodec~='^(hev1|hvc1|hevc|h265)']",'a':"[vcodec~='^(avc|h264)']"}
    br=[]
    b=lambda x:"bv*%s+ba/b%s"%(x,x)
    def add(r):
        for c in [f[k] for k in cod]+['']: br.append(b(r+c))
    if limit:
        w=limit
        for n in [s for s in S if s<limit]: add(f"[width<={w}][width>{n}][height>{limit}]"); w=n
        add(f"[width<={w}][height>{limit}]")
    u=limit
    for l in [s for s in S if not limit or s<limit]:
        add((f"[height<={u}]" if u else "")+f"[height>{l}]"); u=l
    add(f"[height<={u or 0}]")
    br.append("bv*+ba/b" if not limit else f"{b(f'[width<={limit}][height>{limit}]')}/{b(f'[height<=?{limit}]')}/wv*+ba/w")
    return "/".join(br)
import sys
print(sel(int(sys.argv[1]) or None, sys.argv[2]))
