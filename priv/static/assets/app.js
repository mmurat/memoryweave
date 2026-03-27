'use strict';

// app.js — entry point: wires together MWClient and GraphEditor.
// MWClient is created first so the WebSocket connects regardless of
// whether the graph rendering extensions loaded successfully.

(function() {
    // ---- WebSocket client (must come first, independent of Cytoscape) ----
    const client = new MWClient('ws://' + location.host + '/ws', onMessage);
    client.subscribe('graph');

    // ---- Graph editor (CDN extensions may or may not be available) -------
    let editor = null;
    try {
        editor = new GraphEditor('cy');
    } catch (e) {
        console.error('[MW] GraphEditor init failed:', e);
    }

    // ---- Message dispatcher ----------------------------------------------

    function onMessage(msg) {
        switch (msg.op) {
            case 'snapshot':
                if (editor) editor.loadSnapshot(msg);
                break;
            case 'event':
                if (editor) editor.applyEvent(msg.event);
                break;
            case 'batch':
                if (editor) editor.applyBatch(msg.events);
                break;
            case 'falling_behind':
                console.warn('[MW] Server dropped events, requesting snapshot');
                client.send({ op: 'subscribe', target: 'graph' });
                break;
        }
    }

    // ---- Toolbar actions -------------------------------------------------

    const btnEdge = document.getElementById('btn-edge-mode');
    btnEdge.addEventListener('click', () => {
        if (!editor) return;
        const active = editor.toggleEdgeMode();
        btnEdge.textContent = active ? '✖ İptal' : '✚ Kenar';
        btnEdge.style.background = active ? '#7b1fa2' : '';
    });

    document.getElementById('btn-layout').addEventListener('click', () => editor && editor.layout());
    document.getElementById('btn-fit').addEventListener('click',    () => editor && editor.fit());
    document.getElementById('btn-export-png').addEventListener('click', () => editor && editor.exportPng());
    document.getElementById('btn-close-sidebar').addEventListener('click', () => {
        document.getElementById('sidebar').classList.add('hidden');
    });
    document.getElementById('btn-search').addEventListener('click', () => {
        if (editor) editor.search(document.getElementById('search-input').value.trim());
    });
    document.getElementById('search-input').addEventListener('keydown', (e) => {
        if (e.key === 'Enter' && editor) editor.search(e.target.value.trim());
    });
    document.getElementById('toggle-webgl').addEventListener('change', (e) => {
        alert(e.target.checked
            ? 'WebGL etkin — sayfayı yenileyin.'
            : 'WebGL devre dışı — sayfayı yenileyin.');
    });

    // ---- Public API used by context menus --------------------------------

    window.mwApp = {
        sendAddNode: function(position) {
            const label = prompt('Düğüm adı:', 'yeni-düğüm');
            if (!label) return;
            client.send({ op: 'add_node', data: { id: label, label: label, type: 'note' } });
            if (editor) editor.cy.add({
                group: 'nodes',
                data: { id: label, label: label, type: 'note' },
                position: position
            });
        },
        sendRemoveNode: function(nodeId) {
            client.send({ op: 'remove_node', node_id: nodeId });
            if (editor) editor.cy.getElementById(nodeId).remove();
        }
    };
})();
