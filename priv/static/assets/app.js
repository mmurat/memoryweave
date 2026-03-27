'use strict';

// app.js — entry point: wires together MWClient and GraphEditor.

(function() {
    const editor = new GraphEditor('cy');
    const client = new MWClient('ws://' + location.host + '/ws', onMessage);

    // Subscribe to full graph on connect
    client.subscribe('graph');

    // ---- Message dispatcher ----------------------------------------

    function onMessage(msg) {
        switch (msg.op) {
            case 'snapshot':
                editor.loadSnapshot(msg);
                break;

            case 'event':
                editor.applyEvent(msg.event);
                break;

            case 'batch':
                editor.applyBatch(msg.events);
                break;

            case 'falling_behind':
                console.warn('[MW] Server dropped events, requesting snapshot');
                client.send({ op: 'subscribe', target: 'graph' });
                break;

            case 'welcome':
                // Initial connection — nothing to do, subscribe already sent
                break;
        }
    }

    // ---- Toolbar actions -------------------------------------------

    document.getElementById('btn-layout').addEventListener('click', () => editor.layout());
    document.getElementById('btn-fit').addEventListener('click',    () => editor.fit());
    document.getElementById('btn-export-png').addEventListener('click', () => editor.exportPng());
    document.getElementById('btn-close-sidebar').addEventListener('click', () => {
        document.getElementById('sidebar').classList.add('hidden');
    });

    document.getElementById('btn-search').addEventListener('click', () => {
        editor.search(document.getElementById('search-input').value.trim());
    });
    document.getElementById('search-input').addEventListener('keydown', (e) => {
        if (e.key === 'Enter') editor.search(e.target.value.trim());
    });

    document.getElementById('toggle-webgl').addEventListener('change', (e) => {
        alert(e.target.checked
            ? 'WebGL etkin — sayfayı yenileyin (renderer değişikliği için reload gerekli).'
            : 'WebGL devre dışı — sayfayı yenileyin.');
    });

    // ---- Public API used by context menus -------------------------

    window.mwApp = {
        sendAddNode: function(position) {
            const id = 'node-' + Date.now();
            const label = prompt('Düğüm adı:', id);
            if (!label) return;
            client.send({
                op: 'add_node',
                data: { id: label, label: label, type: 'note' }
            });
            // Optimistic: add locally with position
            editor.cy.add({
                group: 'nodes',
                data: { id: label, label: label, type: 'note' },
                position: position
            });
        },

        sendRemoveNode: function(nodeId) {
            client.send({ op: 'remove_node', node_id: nodeId });
            editor.cy.getElementById(nodeId).remove();
        }
    };
})();
