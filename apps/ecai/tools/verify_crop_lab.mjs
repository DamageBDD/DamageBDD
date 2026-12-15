#!/usr/bin/env node
import {readFile} from 'node:fs/promises';
import {replay,replayDecoder} from '../priv/static/js/ecai-crop-model.mjs';
try{const path=process.argv[2];if(!path)throw new Error('Usage: node apps/ecai/tools/verify_crop_lab.mjs receipt.json');const raw=await readFile(path);if(raw.length>200000)throw new Error('Receipt exceeds 200 kB');const data=JSON.parse(raw);if(!await (data.version==='crop-code-v1'?replayDecoder(data):replay(data)))throw new Error('Receipt mismatch');console.log(data.version==='crop-code-v1'?'PASS: code transcription, convention, provenance and result replayed':'PASS: canonical receipt, candidate search, group checks and curve identity replayed');}catch(e){console.error('FAIL:',e.message);process.exitCode=1;}
