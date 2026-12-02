from pathlib import Path
import subprocess,uuid,plistlib,os,sys
repo=Path(__file__).resolve().parents[1]
os.chdir(repo)
evidence=Path(sys.argv[1]).resolve()
evidence.mkdir(parents=True, exist_ok=True)
work=evidence/('ee-notification-integration-'+str(uuid.uuid4()));work.mkdir()
app=work/'Notification Integration Tests.app'; mac=app/'Contents/MacOS';mac.mkdir(parents=True)
subprocess.run(['xcrun','swiftc','-D','EASY_EJECT_TEST_SEAMS',*['Ejector/'+x+'.swift' for x in ['FolderSelectionPanel','ScopedFolder','ImportLocations','ImportReceipt','ImportPreviewPrompt','DroneProfile','ImportDefaults','DroneImportManager','MediaImportEngine','MetadataCleaner','ImportVolumes','ImportEjectPrompt','ImportCompletionNotification','EasyShare','QuickShareImport','QuickSharePrompt']],'Tests/ImportNotificationIntegrationTests.swift','-o',str(mac/'NotificationIntegrationTests')],check=True)
(app/'Contents/Info.plist').write_bytes(plistlib.dumps({'CFBundleIdentifier':'com.ryansmithphotography.EasyEject.notificationtests','CFBundleExecutable':'NotificationIntegrationTests','CFBundlePackageType':'APPL','LSUIElement':True}))
subprocess.run(['codesign','--force','--sign','Developer ID Application: Ryan Smith Photography, LLC (MCJMHBLT27)','--options','runtime',str(app)],check=True)
images = []
mounts = []
try:
 for prefix, size in [('EE-Notification-Test-', '32m'), ('EE-Backup-Test-', '2g')]:
  name = prefix + str(uuid.uuid4())[:8]
  image = work / (name + '.sparseimage')
  subprocess.run(['hdiutil', 'create', '-type', 'SPARSE', '-size', size, '-fs', 'HFS+', '-volname', name, str(image)], check=True, stdout=subprocess.DEVNULL)
  images.append(image)
  subprocess.run(['hdiutil', 'attach', str(image), '-nobrowse'], check=True, stdout=subprocess.DEVNULL)
  mounts.append(Path('/Volumes') / name)
 with (evidence/'integration-tests.log').open('w') as log:
  proc=subprocess.run([str(mac/'NotificationIntegrationTests'),str(mounts[0]),str(work/'support'),str(mounts[1])],stdout=log,stderr=subprocess.STDOUT,timeout=150)
 print((evidence/'integration-tests.log').read_text()[-4500:])
 proc.check_returncode()
finally:
 attached = plistlib.loads(subprocess.check_output(['hdiutil', 'info', '-plist'])).get('images', [])
 for item in attached:
  if item.get('image-path') in {str(image) for image in images}:
   dev = next((entry['dev-entry'] for entry in item.get('system-entities', []) if entry.get('dev-entry')), None)
   if dev: subprocess.run(['hdiutil', 'detach', dev], check=True, stdout=subprocess.DEVNULL)
