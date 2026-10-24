"""Prepare a private, versioned runtime and verify publisher model files."""
import argparse,hashlib,json,shutil,subprocess,zipfile
from pathlib import Path
from huggingface_hub import hf_hub_download

ROOT=Path(__file__).parent
def digest(path):
    with path.open('rb') as stream:return hashlib.file_digest(stream,'sha256').hexdigest()
def stage(text):print(json.dumps({'event':'setup','stage':text}),flush=True)

def main():
    parser=argparse.ArgumentParser()
    parser.add_argument('directory',type=Path)
    parser.add_argument('--model-source',type=Path)
    args=parser.parse_args()
    target=args.directory;manifest=json.loads((ROOT/'manifest.json').read_text())
    assert digest(ROOT/'requirements.lock')==manifest['requirementsSHA256']
    assert digest(ROOT/'mlx-audio-source.zip')==manifest['vendorSHA256']
    vendor=target/'vendor'
    stage('Preparing the optimized runtime…')
    vendor_stage=target/'vendor.installing'
    shutil.rmtree(vendor_stage,ignore_errors=True);vendor_stage.mkdir()
    with zipfile.ZipFile(ROOT/'mlx-audio-source.zip') as archive:archive.extractall(vendor_stage)
    shutil.rmtree(vendor,ignore_errors=True);vendor_stage.rename(vendor)
    model=target/'model';model.mkdir(exist_ok=True)
    total=len(manifest['files'])
    for index,item in enumerate(manifest['files'],1):
        name=item['path'];destination=model/name
        if destination.is_file() and destination.stat().st_size==item['size'] and digest(destination)==item['sha256']:
            continue
        stage(f"Downloading model files ({index}/{total})…")
        source=args.model_source/name if args.model_source else None
        if source is None or not source.is_file() or source.stat().st_size!=item['size'] or digest(source)!=item['sha256']:
            source=Path(hf_hub_download(manifest['repository'],name,revision=manifest['revision']))
        pending=destination.with_name(destination.name+'.installing')
        pending.unlink(missing_ok=True)
        clone=subprocess.run(['/bin/cp','-c',str(source),str(pending)],capture_output=True)
        if clone.returncode:shutil.copyfile(source,pending)
        if pending.stat().st_size!=item['size'] or digest(pending)!=item['sha256']:
            pending.unlink(missing_ok=True)
            raise RuntimeError(f'Model integrity check failed: {name}')
        pending.chmod(0o444);pending.replace(destination)
    (target/'installed.json').write_text(json.dumps({
        'runtimeVersion':manifest['runtimeVersion'],'revision':manifest['revision'],
        'requirementsSHA256':manifest['requirementsSHA256'],'vendorSHA256':manifest['vendorSHA256'],
    },indent=2)+'\n')
    stage('Ready to load')

if __name__=='__main__':main()
