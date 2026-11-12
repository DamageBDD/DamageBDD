import { mountDamageChat } from './bubble.js';
const start = () => { if (!document.querySelector('damage-chat-bubble')) mountDamageChat(); };
if (document.readyState === 'loading') document.addEventListener('DOMContentLoaded', start, { once: true });
else start();
