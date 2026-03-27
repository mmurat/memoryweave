'use strict';

// WebSocket client with exponential-backoff reconnection and sequence tracking.
// Usage: const ws = new MWClient('ws://localhost:8080/ws', onMessage);

class MWClient {
    constructor(url, onMessage) {
        this.url        = url;
        this.onMessage  = onMessage;
        this.lastSeq    = 0;
        this.subs       = [];          // list of subscription objects to re-send on reconnect
        this.retryDelay = 1000;        // current backoff delay ms
        this.maxDelay   = 30000;
        this.jitter     = 0.1;
        this.ws         = null;
        this._connect();
    }

    _connect() {
        this._setStatus('reconnecting');
        this.ws = new WebSocket(this.url);

        this.ws.onopen = () => {
            this.retryDelay = 1000;
            this._setStatus('connected');
            // Resume from last known sequence
            if (this.lastSeq > 0) {
                this.send({ op: 'resume', last_seq: this.lastSeq });
            }
            // Re-establish subscriptions
            this.subs.forEach(sub => this.send(sub));
        };

        this.ws.onmessage = (evt) => {
            let msg;
            try { msg = JSON.parse(evt.data); } catch (e) { return; }

            // Track highest sequence seen
            if (msg.seq)   this.lastSeq = Math.max(this.lastSeq, msg.seq);
            if (msg.events) {
                msg.events.forEach(e => {
                    if (e.seq) this.lastSeq = Math.max(this.lastSeq, e.seq);
                });
            }

            this.onMessage(msg);
        };

        this.ws.onclose = () => {
            this._setStatus('disconnected');
            const jitteredDelay = this.retryDelay * (1 + (Math.random() * 2 - 1) * this.jitter);
            setTimeout(() => this._connect(), jitteredDelay);
            this.retryDelay = Math.min(this.retryDelay * 2, this.maxDelay);
        };

        this.ws.onerror = () => {
            this.ws.close();
        };
    }

    send(msg) {
        if (this.ws && this.ws.readyState === WebSocket.OPEN) {
            this.ws.send(JSON.stringify(msg));
        }
    }

    subscribe(target, nodeId) {
        const sub = nodeId
            ? { op: 'subscribe', target: 'node', node_id: nodeId }
            : { op: 'subscribe', target: target };
        this.subs.push(sub);
        this.send(sub);
    }

    _setStatus(state) {
        const dot   = document.getElementById('status-dot');
        const label = document.getElementById('status-label');
        if (!dot) return;
        dot.className   = 'dot ' + state;
        const labels = { connected: 'Bağlı', disconnected: 'Bağlantı kesildi', reconnecting: 'Yeniden bağlanıyor…' };
        label.textContent = labels[state] || state;
    }
}
