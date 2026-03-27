'use strict';

// GraphEditor — wraps Cytoscape.js with editing extensions.
// Exposes applyEvent(msg) for WebSocket-driven updates.

class GraphEditor {
    constructor(containerId) {
        this.isDragging = false;

        this.cy = cytoscape({
            container: document.getElementById(containerId),

            style: this._buildStylesheet(),

            layout: { name: 'fcose', animate: true, quality: 'proof' },

            // Interaction
            boxSelectionEnabled: true,
            selectionType: 'additive',
            wheelSensitivity: 0.3,

            // Performance
            hideEdgesOnViewport: true,
            textureOnViewport: true,
            pixelRatio: 1,
            motionBlur: false
        });

        this._attachDragGuard();
        this._initEdgeHandles();
        this._initContextMenus();
        this._initDoubleClickAdd();
        this._initNodeSelect();
    }

    // ---- Public: apply a single graph event from the server --------

    applyEvent(event) {
        const cy = this.cy;
        switch (event.type) {
            case 'node_added':
                if (!cy.getElementById(event.node_id).length) {
                    cy.add({
                        group: 'nodes',
                        data: { id: event.node_id, label: event.node_id, ...event.data },
                    });
                }
                break;

            case 'node_removed':
                cy.getElementById(event.node_id).remove();
                break;

            case 'node_data_updated': {
                const node = cy.getElementById(event.node_id);
                if (node.length) node.data(event.facts || {});
                break;
            }

            case 'node_state_changed': {
                const node = cy.getElementById(event.node_id);
                if (!node.length) break;
                node.removeClass('active propagating querying locked');
                node.addClass(event.new_state);
                if (event.new_state === 'propagating') {
                    this._animatePropagationWave(event.node_id);
                }
                break;
            }

            case 'edge_added':
                if (!cy.getElementById(event.src_id + '-' + event.dst_id).length) {
                    cy.add({
                        group: 'edges',
                        data: {
                            id: event.src_id + '-' + event.dst_id,
                            source: event.src_id,
                            target: event.dst_id,
                            rel_type: event.rel_type || 'related'
                        }
                    });
                }
                break;

            case 'edge_removed':
                cy.getElementById(event.src_id + '-' + event.dst_id).remove();
                break;
        }
    }

    // ---- Public: load a full snapshot from server ------------------

    loadSnapshot(snapshot) {
        const cy = this.cy;
        cy.startBatch();
        cy.elements().remove();

        (snapshot.nodes || []).forEach(n => {
            cy.add({
                group: 'nodes',
                data: { id: n.id, label: n.id, type: (n.data && n.data.type) || 'note', ...n.data }
            });
        });

        (snapshot.edges || []).forEach(e => {
            cy.add({
                group: 'edges',
                data: {
                    id: e.source + '-' + e.target,
                    source: e.source,
                    target: e.target,
                    rel_type: e.rel_type || 'related'
                }
            });
        });

        cy.endBatch();
        this._runLayout();
    }

    // ---- Public: apply a batch of events ---------------------------

    applyBatch(events) {
        this.cy.startBatch();
        events.forEach(e => this.applyEvent(e.event || e));
        this.cy.endBatch();
    }

    // ---- Public: search / fit --------------------------------------

    search(query) {
        if (!query) { this.cy.elements().removeClass('faded'); return; }
        const q = query.toLowerCase();
        const matches = this.cy.nodes().filter(n => {
            const label = (n.data('label') || '').toLowerCase();
            return label.includes(q);
        });
        if (matches.length) {
            this.cy.elements().addClass('faded');
            matches.removeClass('faded');
            this.cy.fit(matches, 80);
        }
    }

    fit()    { this.cy.fit(80); }
    layout() { this._runLayout(); }

    exportPng() {
        const blob = this.cy.png({ output: 'blob', bg: '#0f1117', full: true, scale: 2 });
        const url  = URL.createObjectURL(blob);
        const a    = document.createElement('a');
        a.href = url; a.download = 'memoryweave.png'; a.click();
        URL.revokeObjectURL(url);
    }

    // ---- BFS wave animation ----------------------------------------

    _animatePropagationWave(sourceId) {
        const cy = this.cy;
        const root = cy.getElementById(sourceId);
        if (!root.length) return;

        const depthMap = {};
        cy.elements().bfs({
            roots: root,
            visit: (v, e, u, i, depth) => {
                if (!depthMap[depth]) depthMap[depth] = cy.collection();
                depthMap[depth] = depthMap[depth].union(v);
                if (e) depthMap[depth] = depthMap[depth].union(e);
            },
            directed: false
        });

        let d = 0;
        const maxDepth = Math.max(...Object.keys(depthMap).map(Number));

        const step = () => {
            if (d <= maxDepth && depthMap[d]) {
                depthMap[d].addClass('propagating');
                d++;
                setTimeout(step, 400);
            } else {
                setTimeout(() => {
                    cy.elements().removeClass('propagating').removeStyle();
                }, 1500);
            }
        };
        step();
    }

    // ---- Internal setup --------------------------------------------

    _attachDragGuard() {
        this.cy.on('grab', 'node', () => { this.isDragging = true; });
        this.cy.on('free', 'node', () => { this.isDragging = false; });
    }

    _initEdgeHandles() {
        if (typeof this.cy.edgehandles !== 'function') {
            console.warn('[MW] cytoscape-edgehandles not loaded, skipping.');
            return;
        }
        this._eh = this.cy.edgehandles({
            canConnect: (sourceNode, targetNode) =>
                !sourceNode.same(targetNode),
            edgeParams: (sourceNode, targetNode) => ({
                data: {
                    id: sourceNode.id() + '-' + targetNode.id(),
                    rel_type: 'related'
                }
            })
        });
    }

    toggleEdgeMode() {
        if (!this._eh) return;
        this._edgeMode = !this._edgeMode;
        if (this._edgeMode) {
            this._eh.enableDrawMode();
        } else {
            this._eh.disableDrawMode();
        }
        return this._edgeMode;
    }

    _initContextMenus() {
        if (typeof this.cy.contextMenus !== 'function') {
            console.warn('[MW] cytoscape-context-menus not loaded, skipping.');
            return;
        }
        this.cy.contextMenus({
            menuItems: [
                {
                    id: 'remove',
                    content: 'Kaldır',
                    selector: 'node, edge',
                    onClickFunction: (evt) => {
                        const el = evt.target;
                        if (el.isNode()) {
                            window.mwApp && mwApp.sendRemoveNode(el.id());
                        } else {
                            el.remove();
                        }
                    }
                },
                {
                    id: 'add-node',
                    content: 'Yeni Düğüm',
                    coreAsWell: true,
                    onClickFunction: (evt) => {
                        const pos = evt.position || evt.cyPosition;
                        window.mwApp && mwApp.sendAddNode(pos);
                    }
                }
            ]
        });
    }

    _initDoubleClickAdd() {
        this.cy.on('dbltap', (e) => {
            if (e.target === this.cy) {
                const pos = e.position;
                window.mwApp && mwApp.sendAddNode(pos);
            }
        });
    }

    _initNodeSelect() {
        this.cy.on('select', 'node', (e) => {
            const node  = e.target;
            const facts = node.data();
            document.getElementById('sidebar-title').textContent = node.id();
            document.getElementById('sidebar-facts').textContent =
                JSON.stringify(facts, null, 2);
            document.getElementById('sidebar').classList.remove('hidden');
        });
        this.cy.on('unselect', 'node', () => {
            if (!this.cy.$(':selected').length) {
                document.getElementById('sidebar').classList.add('hidden');
            }
        });
    }

    _runLayout() {
        this.cy.layout({
            name: 'fcose',
            animate: true,
            quality: 'proof',
            randomize: false,
            fit: true,
            padding: 60
        }).run();
    }

    // ---- Stylesheet ------------------------------------------------

    _buildStylesheet() {
        return [
            {
                selector: 'node',
                style: {
                    'label':            'data(label)',
                    'font-size':        '12px',
                    'color':            '#e0e0e0',
                    'text-valign':      'center',
                    'text-halign':      'center',
                    'background-color': '#3a3f55',
                    'border-width':     1,
                    'border-color':     '#5a5f7a',
                    'width':            40,
                    'height':           40,
                    'min-zoomed-font-size': 8
                }
            },
            // Node types
            {
                selector: 'node[type = "person"]',
                style: { 'background-color': '#1565c0', 'shape': 'ellipse' }
            },
            {
                selector: 'node[type = "project"]',
                style: { 'background-color': '#2e7d32', 'shape': 'round-rectangle' }
            },
            {
                selector: 'node[type = "topic"]',
                style: { 'background-color': '#e65100', 'shape': 'diamond' }
            },
            {
                selector: 'node[type = "daily_note"]',
                style: { 'background-color': '#555', 'shape': 'tag' }
            },
            // State classes
            {
                selector: 'node.propagating',
                style: {
                    'background-color':    '#c62828',
                    'border-color':        '#ff5252',
                    'border-width':        3,
                    'transition-property': 'background-color border-color',
                    'transition-duration': '0.3s'
                }
            },
            {
                selector: 'node.active',
                style: { 'border-color': '#ff1744', 'border-width': 3 }
            },
            {
                selector: 'node.locked',
                style: { 'border-color': '#ff6f00', 'border-width': 3, 'border-style': 'dashed' }
            },
            {
                selector: 'node.highlighted',
                style: { 'border-color': '#2196f3', 'border-width': 3 }
            },
            {
                selector: '.faded',
                style: { 'opacity': 0.15 }
            },
            // Edges
            {
                selector: 'edge',
                style: {
                    'width':             2,
                    'line-color':        '#4a4f6a',
                    'target-arrow-color':'#4a4f6a',
                    'target-arrow-shape':'triangle',
                    'curve-style':       'bezier',
                    'label':             'data(rel_type)',
                    'font-size':         10,
                    'color':             '#888',
                    'min-zoomed-font-size': 10
                }
            },
            {
                selector: 'edge[rel_type = "knows"]',
                style: { 'line-color': '#1565c0', 'target-arrow-color': '#1565c0' }
            },
            {
                selector: 'edge[rel_type = "works_on"]',
                style: {
                    'line-color':         '#2e7d32',
                    'target-arrow-color': '#2e7d32',
                    'line-style':         'dashed',
                    'line-dash-pattern':  [6, 3]
                }
            },
            {
                selector: 'edge[rel_type = "interested_in"]',
                style: {
                    'line-color':         '#e65100',
                    'target-arrow-color': '#e65100',
                    'line-style':         'dotted'
                }
            },
            // ---- edgehandles styles ------------------------------------
            {
                selector: '.eh-handle',
                style: {
                    'background-color':  '#ff4081',
                    'width':             12,
                    'height':            12,
                    'shape':             'ellipse',
                    'overlay-opacity':   0,
                    'border-width':      12,
                    'border-opacity':    0
                }
            },
            {
                selector: '.eh-hover',
                style: {
                    'background-color': '#ff4081'
                }
            },
            {
                selector: '.eh-source',
                style: {
                    'border-width':  3,
                    'border-color':  '#ff4081'
                }
            },
            {
                selector: '.eh-target',
                style: {
                    'border-width':  3,
                    'border-color':  '#ff4081'
                }
            },
            {
                selector: '.eh-preview, .eh-ghost-edge',
                style: {
                    'background-color':   '#ff4081',
                    'line-color':         '#ff4081',
                    'target-arrow-color': '#ff4081',
                    'source-arrow-color': '#ff4081'
                }
            }
        ];
    }
}
