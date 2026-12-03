(function () {
    var vscodeApi = typeof acquireVsCodeApi !== 'undefined' ? acquireVsCodeApi() : null;

    function post(msg) {
        if (vscodeApi) vscodeApi.postMessage(msg);
    }

    document.getElementById('btn-skill-version').onclick = function () { post({ type: 'selectSkill' }); };
    document.getElementById('btn-skill-rollback').onclick = function () { post({ type: 'rollbackSkill' }); };
    document.getElementById('btn-plugin-update').onclick = function () { post({ type: 'checkPluginUpdate' }); };
    document.getElementById('btn-skill-folder').onclick = function () { post({ type: 'openSkillFolder' }); };

    // ── Marked setup ──────────────────────────────────────────
    if (typeof marked !== 'undefined') {
        marked.setOptions({
            breaks: true,
            gfm: true,
        });
    }

    function renderMarkdown(text) {
        if (typeof marked !== 'undefined') {
            var raw = marked.parse(text);
            return raw;
        }
        return escapeHtml(text);
    }

    // ── DOM refs ──────────────────────────────────────────────
    var appEl = document.getElementById('app');
    var inputAreaEl = document.getElementById('input-area');
    var messagesEl = document.getElementById('chat-messages');
    var thinkingEl = document.getElementById('thinking-indicator');
    var executingEl = document.getElementById('executing-indicator');
    var welcomeEl = document.getElementById('welcome-screen');
    var inputEl = document.getElementById('chat-input');
    var sendBtn = document.getElementById('btn-send');
    var stopBtn = document.getElementById('btn-stop');
    var clearBtn = document.getElementById('btn-clear');
    var promptMenuButton = document.getElementById('prompt-menu-button');
    var promptMenu = document.getElementById('prompt-menu');
    var promptTypeList = document.getElementById('prompt-type-list');
    var promptTemplateList = document.getElementById('prompt-template-list');
    var promptAddTypeBtn = document.getElementById('btn-prompt-add-type');
    var promptAddBtn = document.getElementById('btn-prompt-add');
    var promptEditor = document.getElementById('prompt-editor');
    var promptEditorTitle = document.getElementById('prompt-editor-title');
    var promptEditorContent = document.getElementById('prompt-editor-content');
    var promptSaveBtn = document.getElementById('btn-prompt-save');
    var promptCancelBtn = document.getElementById('btn-prompt-cancel');
    var inputResizeHandle = document.getElementById('input-resize-handle');
    var resourceDot = document.getElementById('resource-dot');
    var stateText = document.getElementById('state-text');
    var dropdownEl = document.getElementById('mention-dropdown');
    var chatContainer = document.getElementById('chat-container');
    var permissionDialog = document.getElementById('permission-dialog');
    var permissionType = document.getElementById('permission-type');
    var permissionDescription = document.getElementById('permission-description');
    var permissionPatterns = document.getElementById('permission-patterns');
    var permissionOnceBtn = document.getElementById('btn-permission-once');
    var permissionAlwaysBtn = document.getElementById('btn-permission-always');
    var permissionRejectBtn = document.getElementById('btn-permission-reject');

    // ── Panel DOM refs ────────────────────────────────────────
    var kbPanel = document.getElementById('knowledge-base-panel');
    var kbSearchInput = document.getElementById('kb-search-input');
    var kbTabs = document.getElementById('kb-tabs');
    var kbList = document.getElementById('kb-list');
    var kbCloseBtn = document.getElementById('btn-kb-close');

    var settingsPanel = document.getElementById('settings-panel');
    var settingsCloseBtn = document.getElementById('btn-settings-close');
    var settingsSaveBtn = document.getElementById('btn-settings-save');
    var settingsCancelBtn = document.getElementById('btn-settings-cancel');

    var knowledgeBaseBtn = document.getElementById('btn-knowledge-base');
    var settingsBtn = document.getElementById('btn-settings');

    var activePanel = null;
    var kbActiveTab = 'all';
    var inputResizeState = null;
    var MIN_INPUT_HEIGHT = 56;
    var MAX_INPUT_HEIGHT = 480;
    var DEFAULT_INPUT_HEIGHT = 96;
    var currentInputHeight = DEFAULT_INPUT_HEIGHT;
    var promptPresets = [];
    var activePromptType = null;
    var promptEditorTarget = null;
    var addingPromptType = false;
    var activePermissionId = null;
    var toolEventsById = {};
    var MAX_TOOL_PROGRESS_CHARS = 1024 * 1024;

    // ── Raw output logger ──────────────────────────────────────
    var rawOutputEl = null;
    var rawOutputVisible = false;
    var rawLineCount = 0;
    var MAX_RAW_LINES = 200;

    function ensureRawOutput() {
        if (!rawOutputEl) {
            rawOutputEl = document.createElement('pre');
            rawOutputEl.id = 'raw-output';
            rawOutputEl.style.cssText =
                'display:none;margin:8px 16px;padding:8px;background:#1e1e1e;color:#ccc;' +
                'font-size:11px;max-height:300px;overflow:auto;border:1px solid #333;border-radius:4px;' +
                'white-space:pre-wrap;word-break:break-all;';
            var toggle = document.createElement('div');
            toggle.style.cssText = 'margin:4px 16px;';
            toggle.innerHTML = '<button id="btn-raw-toggle" style="font-size:11px;padding:2px 8px;background:#333;color:#aaa;border:1px solid #555;border-radius:3px;cursor:pointer;">Show Raw JSON (0)</button>';
            toggle.addEventListener('click', function () {
                rawOutputVisible = !rawOutputVisible;
                rawOutputEl.style.display = rawOutputVisible ? 'block' : 'none';
                document.getElementById('btn-raw-toggle').textContent =
                    (rawOutputVisible ? 'Hide' : 'Show') + ' Raw JSON (' + rawLineCount + ')';
            });
            messagesEl.appendChild(toggle);
            messagesEl.appendChild(rawOutputEl);
        }
    }

    function appendRawLine(line) {
        ensureRawOutput();
        rawLineCount++;
        rawOutputEl.textContent += line + '\n';
        // Trim old lines to avoid memory bloat
        var lines = rawOutputEl.textContent.split('\n');
        if (lines.length > MAX_RAW_LINES) {
            rawOutputEl.textContent = lines.slice(-MAX_RAW_LINES).join('\n');
        }
        rawOutputEl.scrollTop = rawOutputEl.scrollHeight;
        var btn = document.getElementById('btn-raw-toggle');
        if (btn) btn.textContent = (rawOutputVisible ? 'Hide' : 'Show') + ' Raw JSON (' + rawLineCount + ')';
    }

    // ── @mention state ────────────────────────────────────────
    var fileCache = [];
    var dropdownVisible = false;
    var dropdownIndex = -1;
    var mentionStart = -1;
    var shouldAutoScroll = true;
    var AUTO_SCROLL_THRESHOLD = 48;

    function escapeHtml(s) {
        return String(s).replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;');
    }

    function scrollBottom() {
        if (chatContainer && shouldAutoScroll) chatContainer.scrollTop = chatContainer.scrollHeight;
    }

    function isNearChatBottom() {
        if (!chatContainer) return true;
        return chatContainer.scrollHeight - chatContainer.scrollTop - chatContainer.clientHeight <= AUTO_SCROLL_THRESHOLD;
    }

    function updateAutoScroll() {
        shouldAutoScroll = isNearChatBottom();
    }

    function resumeAutoScroll() {
        shouldAutoScroll = true;
        scrollBottom();
    }

    function timeLabel() {
        var d = new Date();
        var h = d.getHours().toString().padStart(2, '0');
        var m = d.getMinutes().toString().padStart(2, '0');
        return h + ':' + m;
    }

    function updateWelcome() {
        var hasMessages = messagesEl.children.length > 0;
        if (welcomeEl) welcomeEl.classList.toggle('hidden', hasMessages);
    }

    function addSystemMessage(text) {
        var div = document.createElement('div');
        div.className = 'message-system';
        div.textContent = text;
        messagesEl.appendChild(div);
        scrollBottom();
        updateWelcome();
    }

    // ── Input resizing ────────────────────────────────────────
    function clampInputHeight(height) {
        var viewportLimit = Math.floor((window.innerHeight || 800) * 0.45);
        var maxHeight = Math.max(MIN_INPUT_HEIGHT, Math.min(MAX_INPUT_HEIGHT, viewportLimit));
        if (!Number.isFinite(height)) return DEFAULT_INPUT_HEIGHT;
        return Math.max(MIN_INPUT_HEIGHT, Math.min(maxHeight, Math.round(height)));
    }

    function setInputHeight(height) {
        var nextHeight = clampInputHeight(height);
        inputEl.style.height = nextHeight + 'px';
        currentInputHeight = nextHeight;
        return nextHeight;
    }

    function startInputResize(e) {
        if (!inputResizeHandle) return;
        e.preventDefault();
        inputResizeState = {
            startY: e.clientY,
            startHeight: inputEl.offsetHeight || inputEl.clientHeight || DEFAULT_INPUT_HEIGHT
        };
        document.body.classList.add('resizing-input');
        inputAreaEl.classList.add('resizing');
    }

    function moveInputResize(e) {
        if (!inputResizeState) return;
        e.preventDefault();
        setInputHeight(inputResizeState.startHeight + inputResizeState.startY - e.clientY);
    }

    function finishInputResize() {
        if (!inputResizeState) return;
        inputResizeState = null;
        document.body.classList.remove('resizing-input');
        inputAreaEl.classList.remove('resizing');
        post({ type: 'saveInputHeight', height: currentInputHeight });
    }

    // ── Prompt presets ────────────────────────────────────────
    function applyPromptTemplate(template) {
        inputEl.value = template.prompt;
        hideDropdown();
        closePromptMenu();
        inputEl.focus();
        inputEl.setSelectionRange(inputEl.value.length, inputEl.value.length);
        inputEl.dispatchEvent(new Event('input'));
    }

    function renderPromptPresets() {
        if (!promptTypeList || !promptTemplateList) return;
        promptTypeList.innerHTML = '';
        var current = getActivePromptGroup();
        activePromptType = current ? current.type : null;
        var roots = promptPresets.filter(function (group) { return !group.parentType; });
        roots.flatMap(function (group) {
            return [group].concat(promptPresets.filter(function (child) { return child.parentType === group.type; }));
        }).forEach(function (group) {
            var button = document.createElement('button');
            button.type = 'button';
            button.className = 'prompt-type-item' + (group.type === activePromptType ? ' active' : '');
            button.setAttribute('data-prompt-type', group.type);
            var title = document.createElement('span');
            title.className = 'prompt-type-title';
            title.textContent = (group.parentType ? '↳ ' : '') + group.title;
            var deleteBtn = document.createElement('span');
            deleteBtn.className = 'prompt-delete';
            deleteBtn.title = '删除类型';
            deleteBtn.textContent = '×';
            button.appendChild(title);
            if (!promptPresets.some(function (child) { return child.parentType === group.type; })) {
                button.appendChild(deleteBtn);
            }
            button.addEventListener('click', function () {
                selectPromptType(group.type);
            });
            deleteBtn.addEventListener('click', function (e) {
                e.stopPropagation();
                deletePromptGroup(group.type);
            });
            promptTypeList.appendChild(button);
        });
        renderPromptTemplates();
    }

    function selectPromptType(type) {
        if (activePromptType === type) return;
        activePromptType = type;
        var items = promptTypeList.querySelectorAll('.prompt-type-item');
        items.forEach(function (item) {
            item.classList.toggle('active', item.getAttribute('data-prompt-type') === type);
        });
        renderPromptTemplates();
    }

    function renderPromptTemplates() {
        if (!promptTemplateList) return;
        promptTemplateList.innerHTML = '';
        promptTemplateList.style.maxHeight = '183px';
        var group = getActivePromptGroup();
        promptAddBtn.disabled = !group;
        promptAddTypeBtn.disabled = !group;
        if (!group || group.templates.length === 0) {
            var empty = document.createElement('div');
            empty.className = 'prompt-empty';
            empty.textContent = '暂无模板';
            promptTemplateList.appendChild(empty);
            return;
        }
        group.templates.forEach(function (template) {
            var button = document.createElement('button');
            button.type = 'button';
            button.className = 'prompt-template-item';
            button.setAttribute('data-prompt-id', template.id);
            var body = document.createElement('span');
            body.className = 'prompt-template-body';
            var title = document.createElement('span');
            title.className = 'prompt-template-title';
            title.textContent = template.title;
            var preview = document.createElement('span');
            preview.className = 'prompt-template-preview';
            preview.textContent = template.prompt.replace(/\s+/g, ' ').slice(0, 80);
            var deleteBtn = document.createElement('span');
            deleteBtn.className = 'prompt-delete';
            deleteBtn.title = '删除模板';
            deleteBtn.textContent = '×';
            body.appendChild(title);
            body.appendChild(preview);
            button.appendChild(body);
            button.appendChild(deleteBtn);
            button.addEventListener('click', function () {
                applyPromptTemplate(template);
            });
            deleteBtn.addEventListener('click', function (e) {
                e.stopPropagation();
                deletePromptTemplate(template.id);
            });
            promptTemplateList.appendChild(button);
        });
    }

    function getActivePromptGroup() {
        return promptPresets.find(function (group) { return group.type === activePromptType; }) || promptPresets[0] || null;
    }

    function openPromptMenu() {
        if (!promptMenu) return;
        promptMenu.style.height = '238px';
        promptMenu.classList.remove('hidden');
        closePromptEditor();
        renderPromptPresets();
    }

    function closePromptMenu() {
        if (promptMenu) promptMenu.classList.add('hidden');
    }

    function savePromptPresets() {
        post({ type: 'savePromptPresets', presets: promptPresets });
    }

    function deletePromptGroup(type) {
        if (promptPresets.some(function (group) { return group.parentType === type; })) return;
        promptPresets = promptPresets.filter(function (group) { return group.type !== type; });
        activePromptType = promptPresets[0] ? promptPresets[0].type : null;
        savePromptPresets();
        renderPromptPresets();
    }

    function deletePromptTemplate(templateId) {
        var group = getActivePromptGroup();
        if (!group) return;
        group.templates = group.templates.filter(function (template) { return template.id !== templateId; });
        savePromptPresets();
        renderPromptTemplates();
    }

    function openPromptEditor(mode) {
        var group = getActivePromptGroup();
        if (!promptEditor || !group) return;
        closePromptMenu();
        addingPromptType = mode === 'type';
        promptEditorTarget = addingPromptType ? (group.parentType || group.type) : group.type;
        promptEditor.classList.remove('hidden');
        promptEditorTitle.value = '';
        promptEditorTitle.placeholder = addingPromptType ? '子类型名称' : '模板名称';
        promptEditorTitle.setAttribute('aria-label', promptEditorTitle.placeholder);
        promptEditorContent.hidden = addingPromptType;
        promptEditorContent.value = addingPromptType ? '' : [
            '## 测试目的\n填写要验证的功能、性能或稳定性目标。',
            '## 测试步骤\n确认测试对象、环境和参数；按确认的方案执行并记录结果。',
            '## 判断条件\n填写通过、失败和中止的判定标准。',
            '## 注意事项\n未经确认不执行；填写异常处置及恢复要求。',
            '## 其他需求\n填写日志、图表、报告格式或其他交付要求。'
        ].join('\n\n');
        promptSaveBtn.textContent = addingPromptType ? '保存子类型' : '保存模板';
        promptEditorTitle.focus();
    }

    function closePromptEditor() {
        if (promptEditor) promptEditor.classList.add('hidden');
        promptEditorTarget = null;
    }

    function savePromptEditor() {
        var group = promptPresets.find(function (item) { return item.type === promptEditorTarget; });
        if (!group) return;
        var title = promptEditorTitle.value.trim();
        if (!title) { promptEditorTitle.focus(); return; }
        var id = 'user-' + Array.from(crypto.getRandomValues(new Uint32Array(2))).join('-');
        if (addingPromptType) {
            promptPresets.push({ type: id, parentType: group.type, title: title, templates: [] });
            activePromptType = id;
        } else {
            var prompt = promptEditorContent.value.trim();
            if (!prompt) { promptEditorContent.focus(); return; }
            group.templates.push({ id: id, title: title, prompt: prompt });
            activePromptType = group.type;
        }
        savePromptPresets();
        openPromptMenu();
    }

    // ── Message rendering ─────────────────────────────────────
    var currentAssistantMsg = null;
    var currentMarkdownEl = null;
    var currentProcessBlock = null;
    var assistantRawMarkdown = '';
    var streamRenderTimer = null;
    var pendingMarkdownBlocks = [];
    var pendingThinkingProcessEcho = null;

    function buildMessageWrapper(role) {
        var wrapper = document.createElement('div');
        wrapper.className = 'message-wrapper ' + role;

        var avatar = document.createElement('div');
        avatar.className = 'message-avatar';
        avatar.textContent = role === 'user' ? 'U' : 'AI';
        wrapper.appendChild(avatar);

        var body = document.createElement('div');
        body.className = 'message-body';

        var header = document.createElement('div');
        header.className = 'message-header';

        var roleSpan = document.createElement('span');
        roleSpan.className = 'message-role';
        roleSpan.textContent = role === 'user' ? 'You' : 'Firmware Agent';
        header.appendChild(roleSpan);

        var timeSpan = document.createElement('span');
        timeSpan.className = 'message-time';
        timeSpan.textContent = timeLabel();
        header.appendChild(timeSpan);

        body.appendChild(header);

        var content = document.createElement('div');
        content.className = 'message-content';
        body.appendChild(content);

        if (role === 'assistant') {
            var actions = document.createElement('div');
            actions.className = 'message-actions';
            var copyBtn = document.createElement('button');
            copyBtn.textContent = '复制';
            copyBtn.addEventListener('click', function () {
                copyMessageContent(content, copyBtn);
            });
            actions.appendChild(copyBtn);
            body.appendChild(actions);
        }

        wrapper.appendChild(body);
        return { wrapper: wrapper, content: content };
    }

    function copyMessageContent(contentEl, btn) {
        var text = contentEl.textContent || '';
        navigator.clipboard.writeText(text).then(function () {
            btn.textContent = '已复制!';
            btn.classList.add('copied');
            setTimeout(function () {
                btn.textContent = '复制';
                btn.classList.remove('copied');
            }, 1500);
        }).catch(function () {
            btn.textContent = '失败';
            setTimeout(function () { btn.textContent = '复制'; }, 1500);
        });
    }

    function addMessage(role, text) {
        if (welcomeEl) welcomeEl.classList.add('hidden');
        var parts = buildMessageWrapper(role);
        messagesEl.appendChild(parts.wrapper);
        if (role === 'assistant') {
            parts.content.classList.add('assistant-composite');
            var markdown = document.createElement('div');
            markdown.className = 'assistant-markdown';
            markdown.innerHTML = renderMarkdown(text);
            parts.content.appendChild(markdown);
            enhanceCodeBlocks(parts.content);
        } else {
            parts.content.textContent = text;
        }
        scrollBottom();
        updateWelcome();
        return parts;
    }

    function ensureAssistantMessage() {
        if (!currentAssistantMsg) {
            var parts = buildMessageWrapper('assistant');
            parts.content.classList.add('assistant-composite');
            messagesEl.appendChild(parts.wrapper);
            currentAssistantMsg = parts;
            currentMarkdownEl = null;
            currentProcessBlock = null;
            assistantRawMarkdown = '';
            updateWelcome();
        }
        return currentAssistantMsg;
    }

    function appendAssistantMarkdown(text) {
        var parts = ensureAssistantMessage();
        if (!currentMarkdownEl) {
            currentMarkdownEl = document.createElement('div');
            currentMarkdownEl.className = 'assistant-markdown';
            parts.content.appendChild(currentMarkdownEl);
            currentProcessBlock = null;
            assistantRawMarkdown = '';
        }
        assistantRawMarkdown += text;
        // Keep token updates cheap; the complete Markdown parse happens on a short timer.
        currentMarkdownEl.textContent = assistantRawMarkdown;
        scheduleStreamMarkdownRender();
        pendingThinkingProcessEcho = null;
        scrollBottom();
    }

    function scheduleStreamMarkdownRender() {
        if (streamRenderTimer !== null) return;
        streamRenderTimer = setTimeout(function () {
            streamRenderTimer = null;
            if (!currentMarkdownEl || !assistantRawMarkdown) return;
            currentMarkdownEl.innerHTML = renderMarkdown(assistantRawMarkdown);
        }, 80);
    }

    function flushStreamMarkdown() {
        if (streamRenderTimer !== null && typeof clearTimeout === 'function') {
            clearTimeout(streamRenderTimer);
        }
        streamRenderTimer = null;
        if (currentMarkdownEl && assistantRawMarkdown) {
            currentMarkdownEl.innerHTML = renderMarkdown(assistantRawMarkdown);
            enhanceCodeBlocks(currentMarkdownEl);
        }
        pendingMarkdownBlocks.forEach(function (body) {
            var text = body.textContent || '';
            if (text) {
                body.innerHTML = renderMarkdown(text);
                enhanceCodeBlocks(body);
            }
        });
        pendingMarkdownBlocks = [];
    }

    function resetAssistantStream() {
        if (streamRenderTimer !== null && typeof clearTimeout === 'function') {
            clearTimeout(streamRenderTimer);
        }
        streamRenderTimer = null;
        currentAssistantMsg = null;
        currentMarkdownEl = null;
        currentProcessBlock = null;
        assistantRawMarkdown = '';
        pendingMarkdownBlocks = [];
        pendingThinkingProcessEcho = null;
        toolEventsById = {};
    }

    function isMarkdownProcessKind(kind) {
        return kind === 'thinking';
    }

    function appendProcessBlock(kind, title, text, isError) {
        var parts = ensureAssistantMessage();
        if (currentMarkdownEl && assistantRawMarkdown) {
            // A process block can interrupt answer text; commit that segment before switching.
            currentMarkdownEl.innerHTML = renderMarkdown(assistantRawMarkdown);
            enhanceCodeBlocks(currentMarkdownEl);
        }
        var markdown = isMarkdownProcessKind(kind);
        var key = kind + '|' + title + '|' + Boolean(isError) + '|' + markdown;
        if (!currentProcessBlock || currentProcessBlock.key !== key) {
            var block = document.createElement('div');
            block.className = 'process-block' + (isError ? ' error' : '');

            var header = document.createElement('div');
            header.className = 'process-block-header';
            header.textContent = title || kind || 'Process';
            block.appendChild(header);

            var body = document.createElement(markdown ? 'div' : 'pre');
            body.className = 'process-block-body ' + (markdown ? 'markdown' : 'plain');
            block.appendChild(body);

            parts.content.appendChild(block);
            currentProcessBlock = { key: key, body: body, kind: kind, text: '', markdown: markdown };
            if (markdown) pendingMarkdownBlocks.push(body);
        }

        var current = currentProcessBlock.text || '';
        var separator = current && kind !== 'thinking' ? '\n' : '';
        currentProcessBlock.text = current + separator + (text || '');
        if (currentProcessBlock.markdown) {
            // Thinking/progress text is shown immediately and parsed only when the run ends.
            currentProcessBlock.body.textContent = currentProcessBlock.text;
        } else {
            currentProcessBlock.body.textContent = currentProcessBlock.text;
        }
        currentProcessBlock.body.scrollTop = currentProcessBlock.body.scrollHeight;
        currentMarkdownEl = null;
        assistantRawMarkdown = '';
        scrollBottom();
    }

    function finalizeAssistantContent() {
        if (!currentAssistantMsg) return;
        flushStreamMarkdown();
        enhanceCodeBlocks(currentAssistantMsg.content);
        resetAssistantStream();
    }

    // ── Code block enhancement ────────────────────────────────
    function enhanceCodeBlocks(container) {
        var pres = container.querySelectorAll('pre');
        pres.forEach(function (pre) {
            if (pre.parentNode && String(pre.parentNode.className || '').split(/\s+/).includes('tool-card-section')) return;
            if (pre.querySelector('.code-block-header')) return;
            var code = pre.querySelector('code');
            var lang = '';
            if (code && code.className) {
                var m = code.className.match(/language-(\w+)/);
                if (m) lang = m[1];
            } else if (code) {
                var txt = code.textContent || '';
                if (/^(function|const |let |var |import |export |class |if \(|for \(|while )/m.test(txt)) lang = 'ts';
                else if (/^(def |class |import |from |if __name__)/m.test(txt)) lang = 'python';
                else if (/^(curl |wget |#!)/m.test(txt)) lang = 'bash';
                else if (/^[{[]/.test(txt.trim())) lang = 'json';
            }

            var header = document.createElement('div');
            header.className = 'code-block-header';

            var langSpan = document.createElement('span');
            langSpan.className = 'code-lang';
            langSpan.textContent = lang || 'code';
            header.appendChild(langSpan);

            var copyBtn = document.createElement('button');
            copyBtn.className = 'code-copy-btn';
            copyBtn.textContent = 'Copy';
            copyBtn.addEventListener('click', function () {
                var codeText = code ? code.textContent : pre.textContent;
                navigator.clipboard.writeText(codeText).then(function () {
                    copyBtn.textContent = 'Copied!';
                    copyBtn.classList.add('copied');
                    setTimeout(function () {
                        copyBtn.textContent = 'Copy';
                        copyBtn.classList.remove('copied');
                    }, 1500);
                });
            });
            header.appendChild(copyBtn);

            pre.insertBefore(header, pre.firstChild);
        });
    }

    // ── Tool events ───────────────────────────────────────────
    function formatToolPayload(value) {
        if (typeof value === 'string') return value || '（无内容）';
        try {
            return JSON.stringify(value == null ? {} : value, null, 2);
        } catch (_) {
            return String(value == null ? '' : value);
        }
    }

    function addToolSection(body, title, content) {
        var section = document.createElement('div');
        section.className = 'tool-card-section';
        var heading = document.createElement('div');
        heading.className = 'tool-card-section-title';
        heading.textContent = title;
        var pre = document.createElement('pre');
        pre.textContent = content;
        section.appendChild(heading);
        section.appendChild(pre);
        body.appendChild(section);
        return { section: section, pre: pre };
    }

    function startToolEvent(id, name, input) {
        if (toolEventsById[id]) {
            toolEventsById[id].label.textContent = name || 'tool';
            toolEventsById[id].inputPre.textContent = formatToolPayload(input);
            return toolEventsById[id];
        }
        if (welcomeEl) welcomeEl.classList.add('hidden');
        var parts = ensureAssistantMessage();
        if (currentMarkdownEl && assistantRawMarkdown) {
            currentMarkdownEl.innerHTML = renderMarkdown(assistantRawMarkdown);
            enhanceCodeBlocks(currentMarkdownEl);
        }

        var card = document.createElement('div');
        card.className = 'tool-card expanded';
        var header = document.createElement('div');
        header.className = 'tool-card-header';
        var chevron = document.createElement('span');
        chevron.className = 'tool-card-chevron';
        chevron.textContent = '▶';
        var icon = document.createElement('span');
        icon.className = 'tool-card-icon';
        icon.textContent = '⚙';
        var label = document.createElement('span');
        label.className = 'tool-card-label';
        label.textContent = name || 'tool';
        var badge = document.createElement('span');
        badge.className = 'tool-card-badge running';
        badge.textContent = 'running';
        header.appendChild(chevron);
        header.appendChild(icon);
        header.appendChild(label);
        header.appendChild(badge);
        var body = document.createElement('div');
        body.className = 'tool-card-body';
        var inputSection = addToolSection(body, '输入', formatToolPayload(input));
        var progressSection = addToolSection(body, '实时状态', '等待 OpenCode 更新...');
        var resultSection = addToolSection(body, '结果', '等待工具完成...');
        card.appendChild(header);
        card.appendChild(body);
        header.addEventListener('click', function () {
            card.classList.toggle('expanded');
        });
        parts.content.appendChild(card);
        currentMarkdownEl = null;
        currentProcessBlock = null;
        assistantRawMarkdown = '';
        var entry = {
            card: card,
            label: label,
            badge: badge,
            inputPre: inputSection.pre,
            progressPre: progressSection.pre,
            resultPre: resultSection.pre,
            incrementalProgressStarted: false,
        };
        toolEventsById[id] = entry;
        scrollBottom();
        updateWelcome();
        return entry;
    }

    function updateToolEvent(id, name, content, append) {
        var entry = toolEventsById[id] || startToolEvent(id, name, {});
        var followTail = entry.progressPre.scrollHeight - entry.progressPre.scrollTop - entry.progressPre.clientHeight < 24;
        if (append) {
            var previous = entry.incrementalProgressStarted ? entry.progressPre.textContent : '';
            var next = previous + (content || '');
            if (next.length > MAX_TOOL_PROGRESS_CHARS) {
                next = '[... \u8f83\u65e9\u7684\u5b9e\u65f6\u8f93\u51fa\u5df2\u6298\u53e0\uff0c\u5b8c\u6574\u5185\u5bb9\u4fdd\u7559\u5728\u6700\u7ec8\u7ed3\u679c ...]\n' +
                    next.slice(-MAX_TOOL_PROGRESS_CHARS);
            }
            entry.progressPre.textContent = next || '\u8fd0\u884c\u4e2d...';
            entry.incrementalProgressStarted = true;
        } else {
            entry.progressPre.textContent = content || '\u8fd0\u884c\u4e2d...';
            entry.incrementalProgressStarted = false;
        }
        if (followTail || !append) entry.progressPre.scrollTop = entry.progressPre.scrollHeight;
        scrollBottom();
    }

    function finishToolEvent(id, content, isError) {
        var entry = toolEventsById[id] || startToolEvent(id, id, {});
        entry.resultPre.textContent = content || '（无输出）';
        entry.resultPre.scrollTop = entry.resultPre.scrollHeight;
        entry.badge.className = 'tool-card-badge ' + (isError ? 'error' : 'success');
        entry.badge.textContent = isError ? 'failed' : 'done';
        entry.card.classList.toggle('error-card', Boolean(isError));
        scrollBottom();
    }

    // ── Thinking ──────────────────────────────────────────────
    function setThinking(visible) {
        thinkingEl.classList.toggle('hidden', !visible);
        scrollBottom();
    }

    // ── Executing ─────────────────────────────────────────────
    function setExecuting(visible) {
        if (executingEl) {
            executingEl.classList.toggle('hidden', !visible);
            scrollBottom();
        }
    }

    // ── Status ────────────────────────────────────────────────
    function setResourceState(state, text) {
        resourceDot.className = 'resource-dot ' + (state || 'idle');
        stateText.textContent = text || '就绪';
    }

    function updatePlanGate(state, text) {
        var resourceState = state === 'executing' ? 'running' : state === 'idle' ? 'idle' : 'busy';
        setResourceState(resourceState, text || '就绪');
        var notice = document.createElement('div');
        notice.className = 'plan-gate-notice ' + state;
        notice.textContent = text || '';
        messagesEl.appendChild(notice);
        scrollBottom();
    }

    function setStatus(running) {
        setResourceState(running ? 'running' : 'idle', running ? '运行中' : '就绪');
        if (running) {
            setExecuting(true);  // 任务一开始就显示执行中指示器
        }
    }

    function showPermissionRequest(msg) {
        activePermissionId = msg.id;
        permissionType.textContent = msg.permissionType || 'unknown';
        permissionDescription.textContent = msg.title || 'OpenCode 请求执行受限操作';
        var patterns = Array.isArray(msg.patterns) ? msg.patterns : [];
        permissionPatterns.textContent = patterns.join('\n');
        permissionPatterns.classList.toggle('hidden', patterns.length === 0);
        permissionDialog.classList.remove('hidden');
        permissionOnceBtn.focus();
    }

    function closePermissionRequest() {
        activePermissionId = null;
        permissionDialog.classList.add('hidden');
        permissionPatterns.textContent = '';
    }

    function replyPermission(response) {
        if (!activePermissionId) return;
        post({ type: 'permissionResponse', id: activePermissionId, response: response });
        closePermissionRequest();
    }

    // ── Mention dropdown ──────────────────────────────────────
    function iconForCategory(cat) {
        switch (cat) {
            case 'scripts': return '📜';
            case 'firmware': return '💾';
            case 'config': return '⚙️';
            default: return '📄';
        }
    }

    function renderDropdown(items, query) {
        dropdownEl.innerHTML = '';
        dropdownIndex = -1;
        if (items.length === 0) {
            dropdownEl.innerHTML = '<div class="mention-empty">没有匹配的文件</div>';
        } else {
            items.forEach(function (item, i) {
                var div = document.createElement('div');
                div.className = 'mention-item';
                div.setAttribute('data-index', i);
                div.innerHTML =
                    '<span class="mention-icon">' + item.icon + '</span>' +
                    '<span class="mention-name">' + escapeHtml(item.name) + '</span>' +
                    '<span class="mention-path">' + escapeHtml(item.path) + '</span>';
                div.addEventListener('click', function () { applyMention(item); });
                dropdownEl.appendChild(div);
            });
        }
        dropdownEl.classList.remove('hidden');
        dropdownVisible = true;
    }

    function hideDropdown() {
        dropdownEl.classList.add('hidden');
        dropdownVisible = false;
        dropdownIndex = -1;
        mentionStart = -1;
    }

    function updateDropdownHighlight() {
        if (dropdownIndex >= 0) {
            var items = dropdownEl.querySelectorAll('.mention-item');
            items.forEach(function (el, i) { el.classList.toggle('active', i === dropdownIndex); });
            var active = items[dropdownIndex];
            if (active) active.scrollIntoView({ block: 'nearest' });
        }
    }

    function applyMention(item) {
        var before = inputEl.value.slice(0, mentionStart);
        var endIdx = mentionStart;
        while (endIdx < inputEl.value.length && !/\s/.test(inputEl.value[endIdx])) { endIdx++; }
        var after = inputEl.value.slice(endIdx);
        inputEl.value = before + item.path + after;
        hideDropdown();
        inputEl.focus();
        var newCursor = before.length + item.path.length;
        inputEl.setSelectionRange(newCursor, newCursor);
    }

    function getMentionQuery() {
        var pos = inputEl.selectionStart != null ? inputEl.selectionStart : inputEl.value.length;
        var text = inputEl.value;
        mentionStart = -1;
        for (var i = pos - 1; i >= 0; i--) {
            if (text[i] === '@') {
                if (i === 0 || /\s/.test(text[i - 1])) {
                    mentionStart = i;
                    break;
                }
            }
            if (/\s/.test(text[i])) break;
        }
        if (mentionStart < 0) return null;
        return text.slice(mentionStart + 1, pos).toLowerCase();
    }

    function filterFiles(query) {
        if (!query) return fileCache.slice(0, 20);
        var q = query.toLowerCase();
        return fileCache.filter(function (f) {
            return f.name.toLowerCase().indexOf(q) >= 0 || f.path.toLowerCase().indexOf(q) >= 0;
        }).slice(0, 20);
    }

    function requestFileList() {
        post({ type: 'listFiles' });
    }

    function checkMention() {
        var query = getMentionQuery();
        if (query === null) {
            if (dropdownVisible) hideDropdown();
            return;
        }
        if (fileCache.length === 0) {
            requestFileList();
            return;
        }
        var matches = filterFiles(query);
        renderDropdown(matches, query);
    }

    // ── Knowledge Base data ───────────────────────────────────
    var knowledgeEntries = [
        {
            id: 'd3000-spec',
            tab: 'board',
            icon: '🖥',
            iconClass: 'board',
            title: 'D3000 板卡规格',
            summary: 'D3000 测试板硬件参数、接口定义与电气特性说明',
            tags: ['d3000', '规格书']
        },
        {
            id: 's5000c-spec',
            tab: 'board',
            icon: '🖥',
            iconClass: 'board',
            title: 'S5000C 板卡规格',
            summary: 'S5000C 板卡硬件参数、GPIO 引脚映射与供电要求',
            tags: ['s5000c', '规格书']
        },
        {
            id: 'e2000-spec',
            tab: 'board',
            icon: '🖥',
            iconClass: 'board',
            title: 'E2000 板卡规格',
            summary: 'E2000 嵌入式板卡规格说明，包含 CPU、内存与外设接口',
            tags: ['e2000', '规格书']
        },
        {
            id: 'ddr-test-procedure',
            tab: 'test',
            icon: '📋',
            iconClass: 'test',
            title: 'DDR 压力测试流程',
            summary: '使用 stress-ng 和自定义 DDR stream 对测试板进行内存压力验证',
            tags: ['ddr', '压力测试', 'stress-ng']
        },
        {
            id: 'firmware-flash-procedure',
            tab: 'test',
            icon: '📋',
            iconClass: 'test',
            title: '固件烧录流程',
            summary: '通过树莓派串口对测试板进行固件烧录的完整操作步骤',
            tags: ['烧录', '串口', 'flash']
        },
        {
            id: 'serial-console-test',
            tab: 'test',
            icon: '📋',
            iconClass: 'test',
            title: '串口登录测试',
            summary: '验证测试板串口登录是否正常，检查 boot 日志输出',
            tags: ['串口', '登录', 'boot']
        },
        {
            id: 'build-firmware',
            tab: 'firmware',
            icon: '🔧',
            iconClass: 'firmware',
            title: '固件构建指南',
            summary: '使用交叉编译工具链构建 D3000/S5000C 固件镜像',
            tags: ['构建', '交叉编译', 'Makefile']
        },
        {
            id: 'flash-layout',
            tab: 'firmware',
            icon: '🔧',
            iconClass: 'firmware',
            title: 'Flash 分区布局',
            summary: '各板卡 Flash 分区表说明 — bootloader、kernel、rootfs 分区',
            tags: ['flash', '分区', 'bootloader']
        },
        {
            id: 'uart-config',
            tab: 'firmware',
            icon: '🔧',
            iconClass: 'firmware',
            title: 'UART 串口配置',
            summary: '树莓派与测试板串口连接参数：波特率、流控、接线方式',
            tags: ['uart', '串口', '波特率']
        },
        {
            id: 'faq-board-not-boot',
            tab: 'faq',
            icon: '❓',
            iconClass: 'faq',
            title: '测试板无法启动',
            summary: '上电后无串口输出 — 检查供电、GPIO 上电命令、串口接线',
            tags: ['启动', '排查', '供电']
        },
        {
            id: 'faq-flash-fail',
            tab: 'faq',
            icon: '❓',
            iconClass: 'faq',
            title: '固件烧录失败',
            summary: 'flash 命令返回错误 — 检查串口占用、固件文件完整性',
            tags: ['烧录', '排查', '串口']
        },
        {
            id: 'faq-lease-expired',
            tab: 'faq',
            icon: '❓',
            iconClass: 'faq',
            title: '资源被自动回收',
            summary: '预约超时释放 — 检查 lease_ttl 设置，长时间测试需续约',
            tags: ['预约', '超时', 'lease']
        }
    ];

    function filterKBEntries(query, tab) {
        return knowledgeEntries.filter(function (entry) {
            var matchTab = tab === 'all' || entry.tab === tab;
            var matchQuery = !query ||
                entry.title.toLowerCase().indexOf(query) >= 0 ||
                entry.summary.toLowerCase().indexOf(query) >= 0 ||
                entry.tags.some(function (t) { return t.toLowerCase().indexOf(query) >= 0; });
            return matchTab && matchQuery;
        });
    }

    function renderKBList(entries) {
        kbList.innerHTML = '';
        if (entries.length === 0) {
            kbList.innerHTML = '<div class="kb-empty">没有匹配的知识条目</div>';
            return;
        }
        entries.forEach(function (entry) {
            var div = document.createElement('div');
            div.className = 'kb-entry';
            div.innerHTML =
                '<div class="kb-entry-icon ' + entry.iconClass + '">' + entry.icon + '</div>' +
                '<div class="kb-entry-body">' +
                '  <div class="kb-entry-title">' + escapeHtml(entry.title) + '</div>' +
                '  <div class="kb-entry-summary">' + escapeHtml(entry.summary) + '</div>' +
                '  <div class="kb-entry-tags">' +
                entry.tags.map(function (t) { return '<span class="kb-tag">' + escapeHtml(t) + '</span>'; }).join('') +
                '  </div>' +
                '</div>';
            div.addEventListener('click', function () {
                post({ type: 'openKnowledgeEntry', entryId: entry.id, entryTitle: entry.title });
            });
            kbList.appendChild(div);
        });
    }

    function refreshKB() {
        var query = kbSearchInput ? kbSearchInput.value.trim().toLowerCase() : '';
        renderKBList(filterKBEntries(query, kbActiveTab));
    }

    // ── Panel management ──────────────────────────────────────
    function openPanel(panelName) {
        closeAllPanels();
        if (panelName === 'kb') {
            kbPanel.classList.remove('hidden');
            activePanel = 'kb';
            if (knowledgeBaseBtn) knowledgeBaseBtn.classList.add('active');
            refreshKB();
            setTimeout(function () { if (kbSearchInput) kbSearchInput.focus(); }, 100);
        } else if (panelName === 'settings') {
            settingsPanel.classList.remove('hidden');
            activePanel = 'settings';
            if (settingsBtn) settingsBtn.classList.add('active');
        }
        appEl.classList.add('panel-open');
        post({ type: 'panelOpened', panel: panelName });
    }

    function closeAllPanels() {
        kbPanel.classList.add('hidden');
        settingsPanel.classList.add('hidden');
        if (knowledgeBaseBtn) knowledgeBaseBtn.classList.remove('active');
        if (settingsBtn) settingsBtn.classList.remove('active');
        activePanel = null;
        appEl.classList.remove('panel-open');
    }

    // ── Inbound messages ──────────────────────────────────────
    window.addEventListener('message', function (e) {
        var msg = e.data;
        switch (msg.type) {
            case 'versionInfo':
                document.getElementById('btn-skill-version').textContent = 'Skill ' + msg.skill;
                document.getElementById('btn-skill-version').disabled = msg.busy;
                document.getElementById('btn-skill-rollback').disabled = msg.busy || !msg.canRollback;
                document.getElementById('btn-plugin-update').textContent = '插件 ' + msg.plugin;
                document.getElementById('btn-plugin-update').disabled = msg.busy;
                document.getElementById('version-status').textContent = msg.status;
                document.getElementById('btn-skill-folder').title = msg.root;
                break;
            case 'assistantMarkdownDelta':
                appendAssistantMarkdown(msg.text);
                break;

            case 'processDelta':
                appendProcessBlock(msg.kind, msg.title, msg.text, msg.isError);
                pendingThinkingProcessEcho = msg.kind === 'thinking' ? String(msg.text || '') : null;
                break;

            case 'chatDelta':
                appendAssistantMarkdown(msg.text);
                break;

            case 'chatComplete':
                finalizeAssistantContent();
                setExecuting(false);
                setThinking(false);
                break;

            case 'thinkingStart':
                setThinking(true);
                break;

            case 'thinkingStop':
                setThinking(false);
                break;

            case 'thinkingDelta':
                // OpenCode currently emits thinking as both processDelta and thinkingDelta.
                // Consume the duplicate echo while still showing standalone thinking events.
                if (pendingThinkingProcessEcho === String(msg.text || '')) {
                    pendingThinkingProcessEcho = null;
                    break;
                }
                pendingThinkingProcessEcho = null;
                appendProcessBlock('thinking', 'Thinking', msg.text, false);
                break;

            case 'toolUse':
                setExecuting(true);
                startToolEvent(msg.id, msg.name, msg.input);
                break;

            case 'toolProgress':
                updateToolEvent(msg.id, msg.name, msg.content, msg.append);
                break;

            case 'toolResult':
                finishToolEvent(msg.id, msg.content, msg.isError);
                break;

            case 'statusUpdate':
                setStatus(msg.running);
                sendBtn.disabled = msg.running;
                stopBtn.disabled = !msg.running;
                if (!msg.running) {
                    setThinking(false);
                    setExecuting(false);
                }
                break;

            case 'historyLoaded':
                messagesEl.innerHTML = '';
                resetAssistantStream();
                (msg.messages || []).forEach(function (message) {
                    addMessage(message.role, message.content);
                });
                updateWelcome();
                break;

            case 'permissionRequest':
                showPermissionRequest(msg);
                break;

            case 'resourceUpdate':
                setResourceState(msg.state, msg.text);
                break;

            case 'planGateUpdate':
                updatePlanGate(msg.state, msg.text);
                break;

            case 'error':
                addSystemMessage('Error: ' + msg.message);
                break;

            case 'debug':
                break;

            case 'raw':
                appendRawLine(msg.line);
                break;

            case 'clearChat':
                messagesEl.innerHTML = '';
                resetAssistantStream();
                rawOutputEl = null;
                rawLineCount = 0;
                shouldAutoScroll = true;
                setExecuting(false);
                setThinking(false);
                setStatus(false);
                closePermissionRequest();
                updateWelcome();
                break;

            case 'uiConfig':
                setInputHeight(msg.inputHeight);
                promptPresets = Array.isArray(msg.promptPresets) ? msg.promptPresets : [];
                renderPromptPresets();
                break;

            case 'fileList':
                fileCache = (msg.files || []).map(function (f) {
                    return {
                        icon: iconForCategory(f.category),
                        name: f.name,
                        path: f.path,
                        category: f.category
                    };
                });
                if (dropdownVisible || getMentionQuery() !== null) {
                    var q = getMentionQuery();
                    if (q !== null) {
                        var matches = filterFiles(q);
                        renderDropdown(matches, q);
                    }
                }
                break;
        }
    });

    // ── Input events ──────────────────────────────────────────
    inputEl.addEventListener('input', function () {
        checkMention();
    });

    inputEl.addEventListener('keydown', function (e) {
        if (dropdownVisible) {
            if (e.key === 'ArrowDown') {
                e.preventDefault();
                var count = dropdownEl.querySelectorAll('.mention-item').length;
                dropdownIndex = Math.min(dropdownIndex + 1, count - 1);
                updateDropdownHighlight();
                return;
            }
            if (e.key === 'ArrowUp') {
                e.preventDefault();
                dropdownIndex = Math.max(dropdownIndex - 1, 0);
                updateDropdownHighlight();
                return;
            }
            if (e.key === 'Enter' && dropdownIndex >= 0) {
                e.preventDefault();
                var activeItem = dropdownEl.querySelector('.mention-item.active');
                if (activeItem) activeItem.click();
                return;
            }
            if (e.key === 'Escape') {
                e.preventDefault();
                hideDropdown();
                return;
            }
            if (e.key === 'Enter') {
                hideDropdown();
            }
        }

        if (e.key === 'Enter' && !e.shiftKey && !dropdownVisible) {
            e.preventDefault();
            sendBtn.click();
        }
    });

    inputEl.addEventListener('blur', function () {
        setTimeout(function () { hideDropdown(); }, 150);
    });

    // ── Chat buttons ──────────────────────────────────────────
    sendBtn.addEventListener('click', function () {
        var text = inputEl.value.trim();
        if (!text) return;
        shouldAutoScroll = true;
        addMessage('user', text);
        inputEl.value = '';
        resetAssistantStream();
        hideDropdown();
        post({ type: 'chatMessage', text: text });
    });

    stopBtn.addEventListener('click', function () {
        post({ type: 'stop' });
    });

    clearBtn.addEventListener('click', function () {
        post({ type: 'clearChat' });
    });

    permissionOnceBtn.addEventListener('click', function () {
        replyPermission('once');
    });

    permissionAlwaysBtn.addEventListener('click', function () {
        replyPermission('always');
    });

    permissionRejectBtn.addEventListener('click', function () {
        replyPermission('reject');
    });

    if (chatContainer) {
        chatContainer.addEventListener('scroll', updateAutoScroll);
    }

    if (inputResizeHandle) {
        inputResizeHandle.addEventListener('mousedown', startInputResize);
        window.addEventListener('mousemove', moveInputResize);
        window.addEventListener('mouseup', finishInputResize);
    }

    if (promptMenuButton) {
        promptMenuButton.addEventListener('click', function () {
            if (promptMenu && promptMenu.classList.contains('hidden')) {
                openPromptMenu();
            } else {
                closePromptMenu();
            }
        });
    }

    if (promptAddBtn) {
        promptAddBtn.addEventListener('click', function () { openPromptEditor('template'); });
    }

    if (promptAddTypeBtn) {
        promptAddTypeBtn.addEventListener('click', function () { openPromptEditor('type'); });
    }

    if (promptSaveBtn) {
        promptSaveBtn.addEventListener('click', savePromptEditor);
    }

    if (promptCancelBtn) {
        promptCancelBtn.addEventListener('click', closePromptEditor);
    }

    // ── Header toolbar buttons ────────────────────────────────
    if (knowledgeBaseBtn) {
        knowledgeBaseBtn.addEventListener('click', function () {
            if (activePanel === 'kb') {
                closeAllPanels();
            } else {
                openPanel('kb');
            }
        });
    }

    if (settingsBtn) {
        settingsBtn.addEventListener('click', function () {
            if (activePanel === 'settings') {
                closeAllPanels();
            } else {
                openPanel('settings');
            }
        });
    }

    // ── KB panel events ───────────────────────────────────────
    if (kbCloseBtn) {
        kbCloseBtn.addEventListener('click', function () {
            closeAllPanels();
        });
    }

    if (kbSearchInput) {
        kbSearchInput.addEventListener('input', function () {
            refreshKB();
        });
    }

    if (kbTabs) {
        kbTabs.addEventListener('click', function (e) {
            var tab = e.target.closest('.kb-tab');
            if (!tab) return;
            kbActiveTab = tab.getAttribute('data-tab');
            kbTabs.querySelectorAll('.kb-tab').forEach(function (t) { t.classList.remove('active'); });
            tab.classList.add('active');
            refreshKB();
        });
    }

    // ── Settings panel events ────────────────────────────────
    if (settingsCloseBtn) {
        settingsCloseBtn.addEventListener('click', function () {
            closeAllPanels();
        });
    }

    if (settingsCancelBtn) {
        settingsCancelBtn.addEventListener('click', function () {
            closeAllPanels();
        });
    }

    if (settingsSaveBtn) {
        settingsSaveBtn.addEventListener('click', function () {
            var settings = {
                coordinatorHost: document.getElementById('setting-coordinator-host').value,
                coordinatorPort: document.getElementById('setting-coordinator-port').value,
                sshKey: document.getElementById('setting-ssh-key').value,
                sshUser: document.getElementById('setting-ssh-user').value,
                autoRelease: document.getElementById('setting-auto-release').checked,
                leaseTtl: document.getElementById('setting-lease-ttl').value,
                logLevel: document.getElementById('setting-log-level').value
            };
            post({ type: 'saveSettings', settings: settings });
            closeAllPanels();
        });
    }

    // ── Init ──────────────────────────────────────────────────
    renderPromptPresets();
    updateWelcome();
    resumeAutoScroll();
    post({ type: 'ready' });
})();
