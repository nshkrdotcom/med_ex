#!/usr/bin/env python3
"""Verify actual installed standalone-owner output using the independent reader."""
import argparse
import json
from pathlib import Path
import sys
from verify_artifact import VerificationError, canonical, measurement, require, read_segment, verify_artifact, verify_wav


def main():
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument('root',type=Path);parser.add_argument('--source',type=Path)
    args=parser.parse_args()
    try:
        require(args.root.is_dir() and not args.root.is_symlink(),'output root')
        known=canonical((args.root/'receipt.mej1').read_bytes(),65424)
        result=verify_artifact(args.root/'attempt',known=known)
        require(result['verified_terminal'],'installed example terminal not independently verified')
        event=measurement(canonical((args.root/'event-only.mej1').read_bytes(),65424))
        index=canonical((args.root/'attempt'/(result['index_digest']+'.index.mej1')).read_bytes())
        require(len(index['stream']['channels'])==2,'non-reference multichannel profile missing')
        native=bytearray();waves=[]
        for segment in index['segments']:
            pcm=read_segment(args.root/'attempt',segment,index['fence']);native.extend(pcm)
            wav=(args.root/('segment-'+segment['first_sample']+'.wav')).read_bytes()
            value=verify_wav(wav)
            require(value['pcm_sha256']==segment['sha256'],'WAV differs from exact native bytes')
            waves.append(value)
        if args.source:
            require(bytes(native)==args.source.read_bytes(),'recorded input native preservation')
        require(waves and event['metrics'],'required waveform/sparse lanes omitted')
        print(json.dumps({'schema':'medex.installed_s9.v4','passed':True,'artifact':result,'wav_segments':len(waves),'sparse_event':event['event_id'],'source_kind':'recorded software trace; no physical device claim'},sort_keys=True))
        return 0
    except (VerificationError,OSError,ValueError,KeyError) as error:
        print('FAIL installed S9: '+str(error),file=sys.stderr);return 1

if __name__=='__main__':raise SystemExit(main())
