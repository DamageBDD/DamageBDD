import {fromSetupURL} from './ntfy-model.js';
const $ = id => document.getElementById(id);
function note(text) { $('notice').hidden = false; $('notice').textContent = text; }
try {
  const c = fromSetupURL(window.location.href);
  $('mobile-server').value = c.server; $('mobile-topic').value = c.topic;
  $('mobile-setup').hidden = false;
  for (const [button,input] of [['copy-server','mobile-server'],['copy-topic','mobile-topic']]) {
    $(button).addEventListener('click',async () => {
      try {await navigator.clipboard.writeText($(input).value); note('Copied. Switch to ntfy and paste the value.');}
      catch {$(input).focus(); $(input).select(); note('Select and copy this value.');}
    });
  }
} catch (e) {note(e.message);}
