import plistlib
d=plistlib.load(open('../omen-mux/Info.plist','rb'))
d.update(CFBundleExecutable='OmenGT',CFBundleIdentifier='local.omen.GT',CFBundleVersion='1.0.7')
libs=d['OSBundleLibraries']

libs['com.apple.iokit.IOPCIFamily']='2.9'
libs["com.apple.kpi.bsd"]="8.0.0"
libs["com.apple.kpi.mach"]="8.0.0"
d['IOKitPersonalities']={k:dict(CFBundleIdentifier=d['CFBundleIdentifier'],IOClass=k,IOProviderClass='IOPCIDevice',IOPCIPrimaryMatch=m,**extra) for k,m,extra in [('OmenGT','0x46a68086',dict(IOMatchCategory='OmenGT')),('OmenXeReserve','0x252010de 0x228e10de',dict(IOProbeScore=900000))]}
personalities=d['IOKitPersonalities']
personalities['OmenXeFramebufferReserve']=dict(personalities['OmenXeReserve'],IOPCIPrimaryMatch='0x252010de',IOMatchCategory='IOFramebuffer')
personalities['OmenEarlyXe']=dict(CFBundleIdentifier=d['CFBundleIdentifier'],IOClass='OmenEarlyXe',IOProviderClass='IOResources',IOResourceMatch='IOKit',IOMatchCategory='OmenEarlyXe',IOProbeScore=900000)
plistlib.dump(d,open('Info.plist','wb'))
