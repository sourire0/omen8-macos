"""OMEN 混合显卡应用规则。默认仅预览，重启目标应用后生效。"""
import argparse, difflib, os, stat, tempfile, pathlib, fcntl
P=pathlib.Path
policy=P('/Library/GPUBundles/nvmtl-gpu-policy.txt')
backup=policy.with_suffix('.omen-previous')
def read(p):
    with os.fdopen(os.open(p,os.O_RDONLY|os.O_NOFOLLOW),'rb') as f:
        st=os.fstat(f.fileno())
        if not stat.S_ISREG(st.st_mode) or st.st_uid or st.st_mode&0o022 or st.st_size>4095:
            raise SystemExit('策略文件权限或大小不合规')
        return f.read().decode()
def edit(text,action,name):
    if not name or name!=name.strip() or not name.isprintable() or len(name.encode())>190 or name in ('WindowServer','loginwindow','kernel_task','launchd'):
        raise SystemExit('请使用普通应用的准确进程名')
    lines=[]
    for line in text.splitlines():
        fields=line.strip().split(None,1)
        if len(fields)==2 and fields[0] in ('nvidia','igpu') and fields[1]==name:continue
        lines.append(line)
    if action!='auto':lines.append(action+' '+name)
    result='\n'.join(lines)+'\n'
    if len(result.encode())>4095:raise SystemExit('超出驱动读取上限')
    return result
def write(p,text):
    fd,name=tempfile.mkstemp(dir=p.parent)
    try:
        with os.fdopen(fd,'wb') as f:
            f.write(text.encode()); f.flush()
            os.fchmod(fd,0o644);os.fsync(fd)
        os.replace(name,p)
    finally:
        P(name).unlink(missing_ok=True)
def main():
    a=argparse.ArgumentParser(description=__doc__)
    a.add_argument('action',choices=['list','igpu','nvidia','auto','restore'],default='list',nargs='?')
    a.add_argument('process',nargs='?')
    a.add_argument('--apply',action='store_true')
    args=a.parse_args()
    if args.action=='list':print(read(policy));return
    if args.apply:
        if os.geteuid():a.error('写入系统规则需要管理员权限')
        lock=os.open(policy.with_suffix('.omen-lock'),os.O_RDWR|os.O_CREAT|os.O_NOFOLLOW,0o600)
        fcntl.flock(lock,fcntl.LOCK_EX)
    old=read(policy)
    new=read(backup) if args.action=='restore' else edit(old,args.action,args.process)
    if old==new:print('规则未变');return
    print(''.join(difflib.unified_diff(old.splitlines(True),new.splitlines(True),n=0)))
    if args.apply:
        write(backup,old)
        write(policy,new)
        if read(policy)!=new:raise SystemExit('回读不一致')
        print('已更新，请重启目标应用')
if __name__=='__main__':main()
