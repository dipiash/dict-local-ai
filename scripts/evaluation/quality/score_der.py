#!/usr/bin/env python3
"""Zero-collar, overlap-inclusive DER on a fully annotated recording interval."""
import argparse
import collections
from functools import lru_cache
import json
import math
from pathlib import Path


def intervals(segments,duration):
    events=collections.defaultdict(list)
    for seg in segments:
        start,end,speaker=seg['start'],seg['end'],seg['speaker']
        if not isinstance(speaker,str) or not speaker or not (math.isfinite(start) and math.isfinite(end) and 0<=start<end<=duration):
            raise ValueError('invalid segment')
        events[start].append((speaker,1))
        events[end].append((speaker,-1))
    return events


def score(record):
    duration=record['duration']
    if not math.isfinite(duration) or duration<=0:
        raise ValueError('duration must be positive')
    re=intervals(record['reference'],duration)
    he=intervals(record['hypothesis'],duration)
    times=sorted(set(re)|set(he)|{0,duration})
    r,h=collections.Counter(),collections.Counter()
    overlap=collections.Counter()
    exclusive_reference=collections.defaultdict(set)
    exclusive_hypothesis=collections.defaultdict(set)
    reference_time=miss=fa=confusion_potential=0.
    for t,next_t in zip(times,times[1:]):
        for active,events in ((r,re),(h,he)):
            for speaker,delta in events.get(t,[]):
                active[speaker]+=delta
                if active[speaker]==0: del active[speaker]
                elif active[speaker]<0: raise ValueError('invalid active counts')
        dt=next_t-t
        reference_time+=len(r)*dt
        miss+=max(0,len(r)-len(h))*dt
        fa+=max(0,len(h)-len(r))*dt
        confusion_potential+=min(len(r),len(h))*dt
        if len(r)==len(h)==1 and dt>0:
            a,b=next(iter(r)),next(iter(h))
            exclusive_reference[a].add(b)
            exclusive_hypothesis[b].add(a)
        for a in r:
            for b in h: overlap[(a,b)]+=dt
    rs=sorted({s['speaker'] for s in record['reference']})
    hs=sorted({s['speaker'] for s in record['hypothesis']})
    if max(len(rs),len(hs))>16:
        raise ValueError('more than 16 speakers: use a validated external scorer with global assignment')
    @lru_cache(maxsize=None)
    def best(i,mask):
        if i==len(rs): return 0.
        v=best(i+1,mask)
        for j,b in enumerate(hs):
            if not (mask & (1<<j)) and overlap[(rs[i],b)]>0:
                v=max(v,overlap[(rs[i],b)]+best(i+1,mask|(1<<j)))
        return v
    correct=best(0,0)
    confusion=max(0.,confusion_potential-correct)
    error=miss+fa+confusion
    return {'reference_speaker_seconds':reference_time,'miss_seconds':miss,
            'false_alarm_seconds':fa,'confusion_seconds':confusion,
            'error_speaker_seconds':error,'der':error/reference_time if reference_time else None,
            'reference_labels':len(rs),'hypothesis_labels':len(hs),
            'extra_hypothesis_labels':max(0,len(hs)-len(rs)),
            'missing_hypothesis_labels':max(0,len(rs)-len(hs)),
            'split_reference_labels':sum(len(v)>1 for v in exclusive_reference.values()),
            'merged_hypothesis_labels':sum(len(v)>1 for v in exclusive_hypothesis.values())}


def score_corpus(records):
    if not isinstance(records,list) or not records:
        raise ValueError('nonempty list required')
    totals=collections.Counter()
    ids=set()
    for record in records:
        key=record['recording_id']
        if not isinstance(key,str) or not key or key in ids:
            raise ValueError('recording_id must be unique')
        ids.add(key)
        for k,v in score(record).items():
            if k!='der': totals[k]+=v
    totals=dict(totals)
    ref=totals['reference_speaker_seconds']
    return dict(totals,der=totals['error_speaker_seconds']/ref if ref else None,recordings=len(records),collar_seconds=0,overlap_scored=True,mapping='optimal one-to-one per recording',release_gate='NOT ESTABLISHED')


def main():
    p=argparse.ArgumentParser(description=__doc__)
    p.add_argument('input',type=Path)
    p.add_argument('--out',type=Path,required=True)
    a=p.parse_args()
    with a.out.open('x') as f:
        json.dump(score_corpus(json.loads(a.input.read_text())),f,indent=2)


if __name__=='__main__': main()
