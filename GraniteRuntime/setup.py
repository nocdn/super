"""Prepare a private, versioned runtime and verify publisher model files."""
import argparse,hashlib,json,shutil,subprocess,zipfile
from pathlib import Path
from huggingface_hub import hf_hub_download
from tqdm import tqdm

ROOT=Path(__file__).parent
def digest(path):
    with path.open('rb') as stream:return hashlib.file_digest(stream,'sha256').hexdigest()
def stage(text):print(json.dumps({'event':'setup','stage':text}),flush=True)

def download_progress(completed, total, size):
    """Report model bytes, including resumed downloads, without terminal output."""
    last_percent = -1

    def report(current):
        nonlocal last_percent
        percent = min(100, (completed + min(size, current)) * 100 // total)
        if percent > last_percent:
            last_percent = percent
            stage(f'Downloading {percent}%')

    class Progress(tqdm):
        def __init__(self, *args, **kwargs):
            # Keep byte accounting enabled even though the app is not a TTY.
            kwargs['disable'] = False
            kwargs['leave'] = False
            super().__init__(*args, **kwargs)
            report(self.n)

        def display(self, *args, **kwargs):
            pass

        def update(self, n=1):
            result = super().update(n)
            report(self.n)
            return result

        # Xet reports reconstructed bytes through update(), and compressed
        # network bytes separately. Do not count the same download twice.
        def update_transfer(self, n):
            pass

        def set_transfer_postfix_str(self, *args, **kwargs):
            pass

    report(0)
    return Progress

def main():
    parser=argparse.ArgumentParser()
    parser.add_argument('directory',type=Path)
    parser.add_argument('--model-source',type=Path)
    args=parser.parse_args()
    target=args.directory;manifest=json.loads((ROOT/'manifest.json').read_text())
    assert digest(ROOT/'requirements.lock')==manifest['requirementsSHA256']
    assert digest(ROOT/'mlx-audio-source.zip')==manifest['vendorSHA256']
    vendor=target/'vendor'
    stage('Setting up model')
    vendor_stage=target/'vendor.installing'
    shutil.rmtree(vendor_stage,ignore_errors=True);vendor_stage.mkdir()
    with zipfile.ZipFile(ROOT/'mlx-audio-source.zip') as archive:archive.extractall(vendor_stage)
    shutil.rmtree(vendor,ignore_errors=True);vendor_stage.rename(vendor)
    model=target/'model';model.mkdir(exist_ok=True)
    total=sum(item['size'] for item in manifest['files']);completed=0
    for item in manifest['files']:
        name=item['path'];destination=model/name
        if destination.is_file() and destination.stat().st_size==item['size']:
            stage('Checking files')
            if digest(destination)==item['sha256']:
                completed+=item['size']
                continue
        source=args.model_source/name if args.model_source else None
        if source is None or not source.is_file() or source.stat().st_size!=item['size'] or digest(source)!=item['sha256']:
            source=Path(hf_hub_download(
                manifest['repository'],name,revision=manifest['revision'],
                tqdm_class=download_progress(completed,total,item['size']),
            ))
        stage('Setting up model')
        pending=destination.with_name(destination.name+'.installing')
        pending.unlink(missing_ok=True)
        clone=subprocess.run(['/bin/cp','-c',str(source),str(pending)],capture_output=True)
        if clone.returncode:shutil.copyfile(source,pending)
        stage('Checking files')
        if pending.stat().st_size!=item['size'] or digest(pending)!=item['sha256']:
            pending.unlink(missing_ok=True)
            raise RuntimeError(f'Model integrity check failed: {name}')
        pending.chmod(0o444);pending.replace(destination)
        completed+=item['size']
    stage('Setting up model')
    (target/'installed.json').write_text(json.dumps({
        'runtimeVersion':manifest['runtimeVersion'],'revision':manifest['revision'],
        'requirementsSHA256':manifest['requirementsSHA256'],'vendorSHA256':manifest['vendorSHA256'],
    },indent=2)+'\n')

if __name__=='__main__':main()
