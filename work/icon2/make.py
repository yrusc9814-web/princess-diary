from PIL import Image, ImageDraw
import statistics
src=Image.open('src.webp').convert('RGB'); N=src.size[0]
px=[src.getpixel((x,y)) for x in range(900,1020,4) for y in range(20,140,4)]
bg=tuple(int(statistics.median(p[k] for p in px)) for k in range(3)); print('bg','#%02X%02X%02X'%bg)
S=1080
def fg_at(dp):  # whole art occupies dp of 108
    A=int(S*dp/108); fg=Image.new('RGBA',(S,S),bg+(255,))
    fg.paste(src.resize((A,A),Image.LANCZOS),((S-A)//2,(S-A)//2)); return fg
P=300
def view(full,kind):
    im=full.resize((P,P),Image.LANCZOS); c=int(P*18/108); im=im.crop((c,c,P-c,P-c)).resize((P,P),Image.LANCZOS)
    m=Image.new('L',(P*4,P*4),0); d=ImageDraw.Draw(m)
    if kind=='circle': d.ellipse([0,0,P*4-1,P*4-1],fill=255)
    else: d.rounded_rectangle([0,0,P*4-1,P*4-1],radius=int(P*4*0.22),fill=255)
    im=im.copy(); im.putalpha(m.resize((P,P),Image.LANCZOS)); return im
rows=[]
for dp in (72,80):
    f=fg_at(dp); f.save(f'full_{dp}.png'); rows.append([view(f,'round'),view(f,'circle')])
W=Image.new('RGB',(2*P+60,2*P+60),(255,255,255))
for r,row in enumerate(rows):
    for c,t in enumerate(row): W.paste(t,(20+c*(P+20),20+r*(P+20)),t)
W.save('preview.png')
