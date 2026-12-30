# SPDX-License-Identifier: MIT
"""Sign an isolated development build using an installed wildcard profile."""
import datetime, hashlib, pathlib, plistlib, subprocess, sys
app = pathlib.Path(sys.argv[1])
udid = sys.argv[2]
bundle = 'me.aaronlau.NanoTCTILab'
ids = subprocess.check_output(['security','find-identity','-v','-p','codesigning'],text=True)
profiles = pathlib.Path.home() / 'Library/Developer/Xcode/UserData/Provisioning Profiles'
for path in profiles.glob('*.mobileprovision'):
    data = path.read_bytes()
    p = plistlib.loads(data[data.index(b'<?xml'):data.index(b'</plist>')+8])
    e = p['Entitlements']
    if (udid not in p.get('ProvisionedDevices', []) or
        p['ExpirationDate'] <= datetime.datetime.now(datetime.timezone.utc).replace(tzinfo=None) or
        not e.get('get-task-allow') or not e['application-identifier'].endswith('.*')):
        continue
    cert = next((h for c in p['DeveloperCertificates'] if (h:=hashlib.sha1(c).hexdigest().upper()) in ids), None)
    if cert:
        break
else:
    sys.exit('No matching local wildcard development profile and identity')
(app/'embedded.mobileprovision').write_bytes(data)
info = app/'Info.plist'
d = plistlib.loads(info.read_bytes())
d.update(CFBundleIdentifier=bundle,CFBundleDisplayName='Nano Lab',MinimumOSVersion='27.0',
         CFBundleSupportedPlatforms=['iPhoneOS'],UIApplicationSceneManifest={
             'UIApplicationSupportsMultipleScenes':False,
             'UISceneConfigurations':{'UIWindowSceneSessionRoleApplication':[
                 {'UISceneConfigurationName':'Nano','UISceneDelegateClassName':'NanoSceneDelegate'}]}})
info.write_bytes(plistlib.dumps(d))
ent = app.parent/'lab.entitlements'
ent.write_bytes(plistlib.dumps({'application-identifier':e['application-identifier'][:-1]+bundle,
    'com.apple.developer.team-identifier':e['com.apple.developer.team-identifier'],'get-task-allow':True}))
subprocess.run(['codesign','-f','-s',cert,'--entitlements',ent,app],check=True)
subprocess.run(['codesign','--verify','--strict','--verbose',app],check=True)
