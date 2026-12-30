import Foundation

/// JXA script templates executed against Apple Notes (`com.apple.Notes`).
nonisolated enum AppleNotesScripts {
    // Notes changes some characters before returning the new revision.
    // Prepare only the outgoing copy. Never touch link attributes, the
    // original history entry or the exact HTML used for conflict detection.
    private static let writePreparation = #"""
    function bodyForNotes(html) {
      // A history copy or replacement may carry a checklist of its own.
      // Notes can flatten it before readback, so reject it before make/set.
      if (hasProtectedComplexMarkup(html)) {
        throw new Error('无法安全写入清单或复杂内容，请在 Apple 备忘录中编辑。');
      }
      const special = /[\u00a0\u200b\ufeff\f\t]|&(?:#|NonBreakingSpace;|Tab;|ZeroWidthSpace;|Negative)/;
      const blocks = /<li\b[^>]*>\s*<(?:div|p|h[1-6]|blockquote)\b/i.test(html);
      if (!blocks && !special.test(html) && !/  |> | </.test(html)) { return html; }

      const verbatim = '<span style="white-space:pre-wrap">';
      let converted = false, skip = 0;
      function preserve(text, offset) {
        if (skip || (!special.test(text) && !/^ | $|  /.test(text))) { return text; }
        // Notes turns U+00A0 into U+0020. Only change text in the outbound
        // copy. Keep &nbsp; padding and escaped literals such as &amp;#160;.
        const spaced = text.replace(/\u00a0|&(?:NonBreakingSpace|#0{0,27}160|#[xX]0{0,27}[aA]0);/g, ' ');
        if (spaced !== text) { converted = true; text = spaced; }
        const decoded = decodeEntities(text);
        if (/[\u00a0\ufeff\f]/.test(decoded)) {
          throw new Error('备忘录会改写特殊空白字符，请先替换或移除这些字符。');
        }
        // Exported HTML contains literal tabs and runs of spaces, even
        // when the first write needed markup to keep them intact. Do not
        // turn newlines used to indent HTML into visible paragraphs.
        if (!/[\r\n]/.test(text) && /[\u200b\t]|^ | $|  /.test(decoded)) {
          if (html.endsWith(verbatim, offset)) { return text; }
          return verbatim + text + '</span>';
        }
        return text;
      }

      // div and p directly wrapping a single item add an extra newline
      // when Notes imports it. Only remove this one unstyled wrapper.
      const tags = new RegExp(markup.source, 'g');
      let result = '', start = 0, itemStart = -1, wrapper = '', found;
      while ((found = tags.exec(html))) {
        result += preserve(html.slice(start, found.index), start);
        start = tags.lastIndex;
        const tag = found[0];
        const hidden = /^<(\/?)(?:head|style|script)(?=[\s/>])/i.exec(tag);
        if (hidden && !/\/\s*>$/.test(tag)) {
          skip = Math.max(0, skip + (hidden[1] ? -1 : 1));
        }
        if (blocks && !skip) {
          if (/^<li\b/i.test(tag)) { itemStart = start; }
          else if (/^<\/li\s*>/i.test(tag)) { itemStart = -1; }
          else if (itemStart >= 0 && /^<(div|p|h[1-6]|blockquote)\b/i.test(tag)) {
            if (found.index !== itemStart || (tag !== '<div>' && tag !== '<p>')) {
              throw new Error('备忘录会改写分项内的段落格式，请先改为普通分项。');
            }
            wrapper = '</' + tag.slice(1);
            continue;
          } else if (wrapper && tag === wrapper && html.startsWith('</li>', start)) {
            wrapper = '';
            continue;
          }
        }
        result += tag;
      }
      result += preserve(html.slice(start), start);
      if (wrapper || ((blocks || converted) &&
          importedText(html).replace(/\u00a0/g, ' ') !== importedText(result))) {
        if (converted) { throw new Error('备忘录会改写特殊空白字符，请先替换或移除这些字符。'); }
        throw new Error('无法无损写入分项，请先核对格式。');
      }
      return result;
    }
    """#

    // Plaintext can distinguish soft breaks and paragraph separators
    // which are invisible in Notes' HTML. Match complete rows as in Swift.
    private static let notesLayout = #"""
    // Accept one placeholder, possibly wrapped in the last run's styles.
    // Never treat spaces, text, another break or an unpaired tag as empty.
    function emptyExportParagraph(line) {
      if (!line.startsWith('<div>') || !line.endsWith('</div>')) { return false; }
      let start = 5, end = line.length - 6;
      const wrapper = /<(b|strong|i|em|u|s|strike|del|code|tt|span|font|a)(?:\s(?:[^<>"']|"[^"]*"|'[^']*')*)?>/y;
      while (end - start > 4) {
        wrapper.lastIndex = start;
        const match = wrapper.exec(line);
        if (!match || !line.endsWith('</' + match[1] + '>', end)) { return false; }
        start = wrapper.lastIndex;
        end -= match[1].length + 3;
      }
      return end - start === 4 && line.startsWith('<br>', start);
    }

    function notesBreaks(html, plain) {
      if (typeof plain !== 'string' || !/[\u2028\u2029]/.test(plain) ||
          !(html.includes('\n') || plain.endsWith('\n'))) { return html; }
      // Frame the last export row for parsing only. All actual rows still
      // have to match, and the receipt keeps both original strings.
      const source = html.replace(/\r\n/g, '\n').replace(/\n$/, '');
      const rows = (plain.endsWith('\n') ? plain : plain + '\n').replace(/\r\n/g, '\n').split(/([\n\u2029])/), output = [];
      let row = 0, joining = false, dash = false;
      const tag = new RegExp('^(?:' + markup.source + ')$');
      const token = new RegExp(markup.source + '|&nbsp;|&(?:lt|gt|amp|quot)|[\\s\\S]', 'gu');
      const trailing = new RegExp(markup.source + '|[;\\u2028]', 'yu');
      for (const line of source.split('\n')) {
        if (!joining && /^<\/?[uo]l>$/i.test(line)) {
          dash = false;
          output.push(line, '\n');
          continue;
        }
        if (!joining && /^<ul\s/i.test(line) && tag.test(line) && listOptions('ul', line).dash) {
          dash = true;
          output.push(line, '\n');
          continue;
        }
        // A real final empty paragraph can occupy the last split field
        // without Notes also appending its optional export terminator.
        if (row === rows.length - 1 && rows[row] === '' && emptyExportParagraph(line)) {
          rows.push('\n', '');
        }
        const text = rows[row++], boundary = rows[row++];
        if (boundary === undefined) { return html; }
        const join = boundary === '\u2029';
        if (!joining && !join && !text.includes('\u2028')) { output.push(line, '\n'); continue; }
        const item = !joining && !join && line.startsWith('<li>') && line.endsWith('</li>');
        if (!item && !(line.startsWith('<div>') && line.endsWith('</div>'))) { return html; }
        // Notes may wrap the placeholder in the last run's inline style.
        const body = (item ? line.slice(4, -5) : line.slice(5, -6))
          .replace(/<br>(?=(?:<\/[a-z]+>)*$)/, '');
        let at = 0, valid = true, terminator = -1;
        function restore(part, offset) {
          if (offset === terminator) { return ''; }
          if (part.length > 1 && part[0] === '<' && part !== '<br>') { return part; }
          if (part === '<br>' || part === '\u2028') {
            if (text[at++] !== '\u2028') { valid = false; }
            return '\u2028';
          }
          if (!item && part === '&') { valid = false; return part; }
          const start = at;
          while (text[at] === '\u2028') { at++; }
          const gap = text.slice(start, at);
          if (part === '&nbsp;') {
            const space = text[at++];
            if (space !== ' ' && space !== '\u00a0') { valid = false; }
            return gap + (space === ' ' ? '&nbsp;' : '&#160;');
          }
          const value = part[0] === '&' && part.length > 1 ? decodeEntities(part + ';') : part;
          if (!text.startsWith(value, at)) { valid = false; }
          at += value.length;
          if (part[0] !== '&' || part.length === 1) { return gap + part; }
          // A semicolon immediately after an entity can be literal Notes
          // text. Only consume an extra one, as in restoreNotesLine.
          const end = offset + part.length;
          let visible = at;
          trailing.lastIndex = end;
          let next;
          while (body[end] === ';' && (next = trailing.exec(body))) {
            if (next[0] !== ';') { continue; }
            while (text[visible] === '\u2028') { visible++; }
            if (text[visible++] !== ';') { terminator = end; break; }
          }
          return gap + '&#' + value.charCodeAt(0) + ';';
        }
        const complete = () => valid && at <= text.length && /^\u2028*$/.test(text.slice(at));
        let restored = body.replace(token, restore);
        // An authored leading dash belongs to the item. Only try a generated
        // label if matching the entire row failed, then verify the full
        // document projection in agreesWithPlainText as usual.
        if (!complete() && dash && item) {
          const prefix = /^(?:[–•-] |\t[–•-]\t)/.exec(text);
          if (!prefix) { return html; }
          at = prefix[0].length;
          valid = true;
          terminator = -1;
          restored = body.replace(token, restore);
        }
        if (!complete()) { return html; }
        if (!joining) { output.push(item ? '<li>' : '<div>'); }
        output.push(restored, text.slice(at), item ? '</li>\n' : join ? '\u2029' : '</div>\n');
        joining = join;
      }
      return !joining && row === rows.length - 1 ? output.join('') : html;
    }
    """#

    // Use the same rendered parts as the plaintext check. Raw HTML offsets
    // cannot locate a link in repeated text after Notes rewrites the markup.
    private static let inlineReadback = #"""
    const rangeTag = /<(?:s|strike|del|sup|sub|hr|h[12]|\/?blockquote)\b|<(?:ol|ul|li)\s|\sstyle\s*=/i;
    const inlineTag = /<(?:a|strong|b|em|i|u|code|tt|pre)\b/i;
    const strikethrough = 8, superscript = 32, subscript = 64, scriptMask = superscript | subscript;
    const title = 256, heading = 512, headingMask = title | heading;
    const inlineTraits = new Map([
      ['h1', title | 1], ['h2', heading | 1],
      ['b', 1], ['strong', 1], ['i', 2], ['em', 2], ['u', 4],
      ['sup', superscript], ['sub', subscript],
      ['s', strikethrough], ['del', strikethrough], ['strike', strikethrough], ['code', 16], ['tt', 16], ['pre', 16]
    ]);

    function styleDeclarations(css) {
      if (!/["'(\\]|\/\*/.test(css)) { return css.split(';'); }
      const rules = [];
      let start = 0, rule = '', depth = 0, quote = '';
      for (let i = 0; i < css.length; i++) {
        const ch = css[i];
        if (ch === '\\') { i++; }
        else if (quote) { if (ch === quote) { quote = ''; } }
        else if (ch === '"' || ch === "'") { quote = ch; }
        else if (ch === '/' && css[i+1] === '*') {
          rule += css.slice(start, i) + ' ';
          const end = css.indexOf('*/', i+2);
          if (end < 0) { start = css.length; break; }
          i = end + 1;
          start = i + 1;
        } else if (ch === '(') { depth++; }
        else if (ch === ')' && depth) { depth--; }
        else if (ch === ';' && !depth) {
          rules.push(rule + css.slice(start, i));
          rule = '';
          start = i+1;
        }
      }
      rules.push(rule + css.slice(start));
      return rules;
    }

    function styleTraits(mask, style, parentMask = 0) {
      const important = new Set();
      for (const rule of styleDeclarations(style.toLowerCase())) {
        const fields = rule.split(':');
        if (fields.length !== 2) { continue; }
        const property = fields[0].trim(), priority = /\s*!\s*important\s*$/;
        const key = property === 'text-decoration' ? 'text-decoration-line' : property;
        if (priority.test(fields[1])) { important.add(key); }
        else if (important.has(key)) { continue; }
        const value = fields[1].replace(priority, '').trim();
        if (key === 'font-weight') {
          const weight = Number(value);
          if (/^(bold|bolder)$/.test(value) || (weight >= 600 && weight <= 1000)) { mask |= 1; }
          else if (/^(normal|lighter)$/.test(value) || (weight > 0 && weight < 600)) { mask &= ~1; }
        } else if (key === 'font-size' && (mask & 1) && !(mask & headingMask)) {
          // Notes emits system headings as bold runs. This is only a
          // readback comparison, never permission to edit arbitrary sizes.
          if (value === '24px') { mask |= title; }
          if (value === '18px') { mask |= heading; }
        } else if (key === 'font-style') {
          if (/^(italic|oblique)\b/.test(value)) { mask |= 2; }
          else if (value === 'normal') { mask &= ~2; }
        } else if (key === 'vertical-align') {
          if (value === 'super') { mask = (mask & ~scriptMask) | superscript; }
          else if (value === 'sub') { mask = (mask & ~scriptMask) | subscript; }
          else if (value === 'baseline') { mask &= ~scriptMask; }
        } else if (key === 'text-decoration-line') {
          // Only replace lines drawn by this element. Ancestor lines persist.
          const lines = value.split(/\s+/), lineMask = 4 | strikethrough;
          mask = (mask & ~lineMask) | (parentMask & lineMask);
          if (lines.includes('underline')) { mask |= 4; }
          if (lines.includes('line-through')) { mask |= strikethrough; }
        }
      }
      return mask;
    }

    // Consume unrelated attributes too, so a quoted value or a URL cannot
    // inject an apparent class, list style or checklist state.
    function tagAttributes() {
      return /[\s/]([^\s=/>]+)(?:\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s>]*)))?/g;
    }

    // Presence sets reversed, including reversed="false". The type is case-sensitive.
    function listOptions(name, tag, parent) {
      const attrs = tagAttributes();
      let attr, reversed = false, type, css, dash;
      while ((attr = attrs.exec(tag))) {
        const key = attr[1].toLowerCase();
        if (key === 'reversed') { reversed = name === 'ol'; continue; }
        if (key !== 'type' && key !== 'style' && !(key === 'class' && name === 'ul')) { continue; }
        const value = decodeEntities(attr[2] || attr[3] || attr[4] || '');
        if (key === 'type' && type === undefined) { type = value; }
        else if (key === 'style' && css === undefined) { css = value; }
        else if (key === 'class' && dash === undefined) {
          dash = value.toLowerCase().split(/\s+/).includes('apple-dash-list');
        }
      }
      let marker = '', important = false;
      if (css) {
        for (const declaration of styleDeclarations(css)) {
          const rule = /^\s*list-style(?:-type)?\s*:\s*([\s\S]+?)\s*$/i.exec(declaration);
          if (!rule) { continue; }
          const priority = /\s*!\s*important\s*$/i;
          if (priority.test(rule[1])) { important = true; }
          else if (important) { continue; }
          marker = rule[1].replace(priority, '').trim();
        }
      }
      // A decimal list or a standard bullet is already covered by the text check.
      // On a single item the same declaration can instead override its parent.
      const list = name === 'li' ? parent : name;
      if (list !== 'custom') {
        const unordered = list === 'ul';
        if (marker.toLowerCase() === (unordered ? 'disc' : 'decimal')) { marker = ''; }
        if (unordered ? type && type.toLowerCase() === 'disc' : type === '1') { type = ''; }
      }
      const signature = reversed || type || marker ? JSON.stringify([name, reversed, type || '', marker]) : '';
      return { reversed, signature, dash };
    }

    class InlineReadback {
      constructor() {
        this.parts = [];
        this.numbering = [];
        this.listParents = [];
        this.runs = [];
        this.stack = [];
        this.active = {mask: 0, href: null};
      }

      tag(name, raw, close) {
        if (name === 'ol' || name === 'ul' || name === 'li') {
          const parent = this.listParents[this.listParents.length - 1];
          const {signature, dash} = close ? {signature: ''} : listOptions(name, raw, parent);
          // A dash is editable. Check that it stays structural on readback
          // without treating it as an unsupported custom numbering style.
          this.numbering.push(dash ? 'dash:' + signature : signature);
          if (name !== 'li') {
            if (close) { this.listParents.pop(); }
            else { this.listParents.push(signature ? 'custom' : name); }
          }
        }
        if (close) {
          if (name === this.active.name) { this.active = this.stack.pop(); }
          return;
        }
        const trait = inlineTraits.get(name) || 0;
        if (!trait && name !== 'a' && !/\sstyle\s*=/i.test(raw) && this.active.name !== name) { return; }
        let mask = (trait & scriptMask ? this.active.mask & ~scriptMask : this.active.mask) | trait;
        let href = this.active.href;
        const attrs = /"[^"]*"|'[^']*'|\s(href|style)\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s>]+))/gi;
        let attr;
        while ((attr = attrs.exec(raw))) {
          if (!attr[1]) { continue; }
          const value = decodeEntities(attr[2] || attr[3] || attr[4] || '');
          if (attr[1].toLowerCase() === 'style') { mask = styleTraits(mask, value, this.active.mask); }
          else if (name === 'a') { href = value; }
        }
        this.stack.push(this.active);
        this.active = {name, mask, href};
      }

      // A typed en dash and a generated one can look identical. Count
      // generated labels in the list signature and check each position
      // through the same Unicode and entity repairs as text styles.
      markDash(index) {
        const generatedDash = 128;
        this.numbering.push('dash-item');
        this.runs.push({index, limit: index + 1, mask: generatedDash, href: null});
      }

      mark(index) {
        const {mask, href} = this.active;
        if (!mask && href === null) { return; }
        // One escaped character can straddle a neutral wrapper.
        const last = this.runs[this.runs.length - 1];
        if (last && last.limit === index && last.mask === mask && last.href === href) { last.limit++; }
        else { this.runs.push({index, limit: index + 1, mask, href}); }
      }

      // Positions use decomposed Unicode, as in matchesReferences. Repair
      // escaped entities once, using the whole-document decision for each.
      ranges(repairs) {
        if (this.active.href !== null) { throw new Error('无法核对备忘录中的链接'); }
        let next = 0, delta = 0, position = 0, index = 0;
        function corrected(at) {
          while (repairs && next < repairs.length && repairs[next].index < at) {
            const edit = repairs[next];
            if (at < edit.index + edit.token.length) {
              if (edit.value !== edit.token) { throw new Error('无法核对备忘录中的格式边界'); }
              break;
            }
            delta += edit.value.length - edit.token.length;
            next++;
          }
          return at + delta;
        }
        const links = [], styles = [], rules = [], quotes = [];
        let quoteStart = 0;
        for (const run of this.runs) {
          // importedText removes the final paragraph's synthetic newline.
          if (run.rule || run.quote !== undefined) {
            while (index < run.index && index < this.parts.length) {
              position += this.parts[index++].normalize('NFD').length;
            }
            const at = corrected(position);
            if (run.rule) { rules.push(at); continue; }
            // A final quoted blank paragraph still owns its line break.
            const edge = at + (run.index > this.parts.length ? 1 : 0);
            if (run.quote) { quoteStart = edge; }
            else if (edge > quoteStart) {
              // Notes may split one block into adjacent quoted paragraphs.
              if (quotes[quotes.length - 1] === quoteStart) { quotes.pop(); }
              else { quotes.push(quoteStart); }
              quotes.push(edge);
            }
            continue;
          }
          while (index < run.index) { position += this.parts[index++].normalize('NFD').length; }
          const start = corrected(position);
          while (index < run.limit) { position += this.parts[index++].normalize('NFD').length; }
          const end = corrected(position);
          if (run.mask) { styles.push({start, end, mask: run.mask}); }
          if (run.href === null) { continue; }
          const last = links[links.length - 1];
          if (last && last.end === start && last.href === run.href) { last.end = end; }
          else { links.push({start, end, href: run.href}); }
        }
        return {links, styles, rules, quotes};
      }
    }

    function verifyInline(expected, saved, text, repairs, allowLocalQuoteFallback, previousHTML) {
      // History copies can contain protected lists. Comparing decimal projections
      // alone would accept a dropped reversed flag or a rewritten label style.
      if ((expected.numbering.some(Boolean) || saved.numbering.some(Boolean)) &&
          JSON.stringify(expected.numbering) !== JSON.stringify(saved.numbering)) {
        throw new Error('STICKYNOTE_ERR_READBACK[numbering]');
      }
      const before = expected.ranges(null), after = saved.ranges(repairs);
      // Only a complete flattening can use a local copy. A changed subset,
      // moved range or unexpected new quote has no safe implicit merge.
      const flattened = allowLocalQuoteFallback === true && before.quotes.length > 0 && !after.quotes.length;
      if (!flattened && (before.quotes.length !== after.quotes.length ||
          before.quotes.some((edge, i) => edge !== after.quotes[i]))) {
        throw new Error('STICKYNOTE_ERR_READBACK[quote]');
      }
      if (before.rules.length !== after.rules.length || before.rules.some((at, i) => at !== after.rules[i])) {
        throw new Error('STICKYNOTE_ERR_READBACK[rule]');
      }
      let next = 0;
      for (const link of before.links) {
        while (next < after.links.length && after.links[next].start < link.start) { next++; }
        const actual = after.links[next++];
        if (!actual || actual.start !== link.start || actual.end !== link.end ||
            !sameDestination(link.href, actual.href)) {
          throw new Error('STICKYNOTE_ERR_READBACK[link]');
        }
      }
      // Notes can add emphasis and auto-link URLs, split styled spans and
      // move whitespace between them. Check traits on non-whitespace text.
      if (before.styles.length || after.styles.length) {
        text = text.normalize('NFD');
        const lost = missingStyleMask(before.styles, after.styles, text, ~0);
        // A strike left behind after removal or extended past the selection
        // changes the text's meaning. Only first-line heading emphasis can be automatic.
        let hadHeading = before.styles.some(run => run.mask & headingMask);
        // Notes may add a default title. If the user deliberately removed
        // the last existing heading, a receipt retaining it is not success.
        if (!hadHeading && previousHTML && after.styles.some(run => run.mask & headingMask)) {
          const previous = new InlineReadback();
          importedText(previousHTML, false, false, false, previous);
          hadHeading = previous.ranges(null).styles.some(run => run.mask & headingMask);
        }
        const extra = missingStyleMask(after.styles, before.styles, text,
                                       strikethrough | scriptMask | (hadHeading ? headingMask : 0));
        const changed = lost | extra;
        if (changed) {
          // The low four bits describe the toolbar styles, including strikes
          // retained after removal. Heading tags imply bold, so report those first.
          const inlineIssues = [
            null, 'bold', 'italic', 'boldItalic',
            'underline', 'boldUnderline', 'italicUnderline', 'boldItalicUnderline',
            'strike', 'boldStrike', 'italicStrike', 'boldItalicStrike',
            'underlineStrike', 'boldUnderlineStrike', 'italicUnderlineStrike', 'boldItalicUnderlineStrike'
          ];
          const issue = changed & headingMask ? 'heading' :
                        changed & 15 ? inlineIssues[changed & 15] :
                        lost & 16 ? 'monospace' : changed & scriptMask ? 'scriptPosition' :
                        changed & 128 ? 'numbering' : 'formatting';
          throw new Error('STICKYNOTE_ERR_READBACK[' + issue + ']');
        }
      }
      return flattened;
    }

    function missingStyleMask(expected, saved, text, mask) {
      let next = 0, missing = 0;
      for (const run of expected) {
        const required = run.mask & mask;
        if (!required) { continue; }
        let at = run.start;
        while (at < run.end) {
          while (next < saved.length && saved[next].end <= at) { next++; }
          const actual = saved[next];
          const covered = actual && actual.start <= at;
          const end = actual ? Math.min(run.end, covered ? actual.end : actual.start) : run.end;
          const difference = required & ~(covered ? actual.mask : 0);
          if (difference && /\S/.test(text.slice(at, end))) { missing |= difference; }
          at = end;
        }
      }
      return missing;
    }
    """#

    // Match the same complete runs as AppleNotesHTMLCodec.systemHeading.
    // Neither the font name nor a bold 18/24 px span is safe in isolation.
    private static let systemHeadingGuard = #"""
    function systemHeadingEnd(text, at) {
      const take = token => {
        if (!text.startsWith(token, at)) { return false; }
        at += token.length;
        return true;
      };
      function attribute(tag, key) {
        if (!take('<' + tag)) { return null; }
        const end = text.indexOf('>', at);
        if (end < 0) { return null; }
        const raw = text.slice(at, end);
        if (/[^\x00-\x7f]|\x0b/.test(raw)) { return null; }
        const match = /^\s+([a-zA-Z]+)\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s"'<>]+))\s*$/.exec(raw);
        if (!match || match[1].toLowerCase() !== key) { return null; }
        at = end + 1;
        return match[2] || match[3] || match[4] || '';
      }
      let size, face, hasText = false, hasTrait = false, hasStrike = false, plainEnd = false, br = false;
      while (take('<b>')) {
        const font = text.startsWith('<font', at);
        if (br || (face !== undefined && face !== font)) { return 0; }
        face = font;
        if (face && attribute('font', 'face') !== '.AppleSystemUIFontBold') { return 0; }
        const italic = take('<i>'), underline = take('<u>');
        const strike = ['strike', 's', 'del'].find(tag => take('<' + tag + '>'));
        const style = attribute('span', 'style');
        const match = style && /^\s*font-size\s*:\s*(24|18)px\s*;?\s*$/i.exec(style);
        if (!match || (size && match[1] !== size)) { return 0; }
        size = match[1];
        br = take('<br>');
        if (!br) {
          const end = text.indexOf('<', at);
          if (end <= at) { return 0; }
          at = end;
          hasText = true;
          plainEnd = !italic && !underline && !strike;
          hasTrait = hasTrait || !plainEnd;
          hasStrike = hasStrike || strike === 'strike';
        }
        if (!take('</span>') || (strike && !take('</' + strike + '>')) ||
            (underline && !take('</u>')) || (italic && !take('</i>')) ||
            (face && !take('</font>')) || !take('</b>')) { return 0; }
      }
      return hasText && (face || (hasTrait && br) || (hasStrike && plainEnd)) &&
             text.startsWith('</div>', at) ? at : 0;
    }
    """#

    /// Shared JS preamble providing localized trash filtering, and lookup helpers.
    private static let preamble = """
    ObjC.import('Foundation');

    let _cachedTrashNames = null;
    function getLocalizedTrashNames() {
      if (_cachedTrashNames) { return _cachedTrashNames; }
      const names = new Set([
        'Recently Deleted',
        '最近删除',
        '最近刪除',
        '最近削除した項目',
        '최근 삭제된 항목',
        'Zuletzt gelöscht',
        'Supprimés récemment',
        'Eliminado recientemente',
        'Eliminados recientemente',
        'Eliminati di recente',
        'Recent verwijderd',
        'Apagados recentemente',
        'Недавно удаленные',
        'Ostatnio usunięte',
        'Son Silinenler',
        'Đã xóa gần đây',
        'เพิ่งลบล่าสุด',
        'Senast raderade',
        'Nylig slettet',
        'Senest slettet',
        'Äskettäin poistetut'
      ]);
      // A worker can restart between listing folders and deleting a note.
      // Resolve the active locale once, whichever operation reaches a folder first.
      const bundlePaths = [
        '/System/Library/PrivateFrameworks/NotesShared.framework',
        '/System/Applications/Notes.app'
      ];
      for (let i = 0; i < bundlePaths.length; i++) {
        try {
          const bundle = $.NSBundle.bundleWithPath(bundlePaths[i]);
          if (bundle && !bundle.isNil()) {
            const localized = ObjC.unwrap(
              bundle.localizedStringForKeyValueTable('Recently Deleted', 'Recently Deleted', 'Localizable')
            );
            if (localized) { names.add(localized); }
          }
        } catch (e) {}
      }
      _cachedTrashNames = names;
      return names;
    }

    function isTrashFolderName(name) {
      return getLocalizedTrashNames().has(String(name || ''));
    }

    function isNoteInTrash(note) {
      try {
        const container = note.container();
        if (container && isTrashFolderName(container.name())) { return true; }
      } catch (e) {}
      return false;
    }

    function findFolderById(notesApp, targetId) {
      try {
        const direct = notesApp.folders.byId(targetId);
        if (direct && direct.id() === targetId) {
          if (isTrashFolderName(direct.name())) { return null; }
          return direct;
        }
      } catch (e) {}
      function search(folders, seenIds) {
        for (let i = 0; i < folders.length; i++) {
          const folder = folders[i];
          const id = folder.id();
          if (typeof id !== 'string' || !id) { incompleteFolder(); }
          if (seenIds.has(id)) { continue; }
          seenIds.add(id);
          if (isTrashFolderName(folder.name())) { continue; }
          if (id === targetId) { return folder; }
          const children = folder.folders();
          if (children && children.length > 0) {
            const nested = search(children, seenIds);
            if (nested) { return nested; }
          }
        }
        return null;
      }
      const seenIds = new Set();
      const accounts = notesApp.accounts();
      for (let i = 0; i < accounts.length; i++) {
        const found = search(accounts[i].folders(), seenIds);
        if (found) { return found; }
      }
      return null;
    }

    function findNoteById(notesApp, targetId) {
      try {
        const direct = notesApp.notes.byId(targetId);
        if (direct && direct.id() === targetId && !isNoteInTrash(direct)) { return direct; }
      } catch (e) {}
      // A failed fallback lookup is not evidence of deletion.
      const matches = notesApp.notes.whose({ id: targetId })();
      if (!Array.isArray(matches)) { throw new Error('无法确认备忘录查询结果'); }
      if (matches.length > 0) {
        if (matches.length !== 1 || matches[0].id() !== targetId) {
          throw new Error('备忘录查询结果发生变化，请重试');
        }
        if (!isNoteInTrash(matches[0])) { return matches[0]; }
      }
      return null;
    }

    // Global identifiers survive moves. Check both the identity of a potentially
    // positional object specifier and membership in the requested workspace.
    function verifyNote(note, payload) {
      if (note.id() !== payload.noteID) { throw new Error('备忘录标识已变化，请重试'); }
      if (payload.folderID !== undefined && String(note.container().id()) !== payload.folderID) {
        throw new Error('STICKYNOTE_ERR_NOTE_NOT_FOUND[' + payload.noteID + ']');
      }
    }

    function readLock(note) {
      const locked = note.passwordProtected();
      if (typeof locked !== 'boolean') { throw new Error('无法核对备忘录锁定状态'); }
      return locked;
    }

    function readNoteContent(note, payload) {
      verifyNote(note, payload);
      const isLocked = readLock(note);
      let title = '';
      let htmlBody = '';
      let plainText = '';
      let attachmentCount = 0;
      try { title = String(note.name() || ''); } catch (e) {}
      if (!isLocked) {
        // Both editors and agents need a complete snapshot. Never turn a failed
        // Apple Event into an empty body or pair old HTML with new plain text.
        htmlBody = note.body();
        attachmentCount = note.attachments.length;
        plainText = note.plaintext();
      }
      const modifiedAtMs = safeDateMs(note.modificationDate());
      if (!isLocked) {
        if (modifiedAtMs <= 0) { throw new Error('无法核对备忘录修改时间'); }
        if (typeof htmlBody !== 'string' || typeof plainText !== 'string' ||
            !Number.isSafeInteger(attachmentCount) || attachmentCount < 0) {
          throw new Error('无法确认备忘录正文，返回的数据不完整');
        }
        if (note.plaintext() !== plainText || note.body() !== htmlBody) {
          throw new Error('无法确认备忘录正文，读取期间内容有变化');
        }
        if (readLock(note)) { throw new Error('无法确认备忘录正文，锁定状态已变化'); }
        if (attachmentCount === 0 && !hasProtectedComplexMarkup(htmlBody) &&
            !matchesNotesBody(htmlBody, plainText)) {
          // Diagnosis only. Never use a collapsed projection to accept a read,
          // advance the write baseline or expose document text in the error.
          const rows = text => text.replace(/\\r\\n?/g, '\\n').normalize('NFC').split('\\n').filter(Boolean).join('\\n');
          const visible = rows(importedText(confirmedHTML(htmlBody, plainText), false, true));
          if (visible === rows(plainText)) {
            throw new Error('无法确认备忘录正文，富文本和纯文本的空行不一致');
          }
          throw new Error('无法确认备忘录正文，富文本和纯文本不一致');
        }
      }
      verifyNote(note, payload);
      return {
        id: payload.noteID, title: title, htmlBody: htmlBody, plainText: plainText,
        attachmentCount: attachmentCount, isLocked: isLocked, modifiedAtMs: modifiedAtMs
      };
    }

    // Notes rewrites block wrappers, styling and character references. Compare
    // the text that survives the import before adopting its HTML as a baseline.
    const markup = /<!--[\\s\\S]*?-->|<\\/?[a-zA-Z!](?:[^<>"']|"[^"]*"|'[^']*')*>/g;
    \(notesLayout)
    \(writePreparation)
    function importedText(html, nativeLayout = false, omitListMarkers = false, notesSubmission = false,
                          inline = null, dashLabel = '–') {
      // Ordinary editor paragraphs need no per-tag parsing. Fall back for
      // nested markup, significant blank lines, or source whitespace.
      if (html.startsWith('<div>') && html.endsWith('</div>') && !/[\\r\\n]/.test(html)) {
        const text = html.slice(5, -6).replace(/<\\/div><div>/g, '\\n');
        if (!text.includes('<') && !text.startsWith('\\n') &&
            !text.endsWith('\\n') && !text.includes('\\n\\n')) {
          return decodeEntities(text).normalize('NFC');
        }
      }
      const tags = new RegExp(markup.source, 'g');
      const parts = [], lists = [];
      if (inline) { inline.parts = parts; }
      let start = 0, lineOpen = false, pendingSpace = false, marker = false;
      let pre = 0, skip = 0, quoteDepth = 0, found;
      const spaces = /[\\r\\n]/.test(html) && /\\sstyle\\s*=/i.test(html) ? [] : null;
      function trackSpaces(name, tag, close) {
        if (close) {
          for (let i = spaces.length - 1; i >= 0; i--) {
            if (spaces[i].name === name) { spaces.length = i; break; }
          }
          return;
        }
        const attrs = /"[^"]*"|'[^']*'|\\sstyle\\s*=\\s*(?:"([^"]*)"|'([^']*)'|([^\\s>]+))/gi;
        let attr, preserve;
        while ((attr = attrs.exec(tag))) {
          const value = attr[1] || attr[2] || attr[3];
          if (!value) { continue; }
          let important = false;
          for (const declaration of styleDeclarations(decodeEntities(value).toLowerCase())) {
            const property = /^\\s*white-space\\s*:\\s*([\\s\\S]+?)\\s*$/.exec(declaration);
            if (!property) { continue; }
            const priority = /\\s*!\\s*important\\s*$/;
            if (priority.test(property[1])) { important = true; }
            else if (important) { continue; }
            const mode = property[1].replace(priority, '').trim();
            if (/^(pre|pre-wrap|break-spaces)$/.test(mode)) { preserve = true; }
            else if (/^(normal|nowrap)$/.test(mode)) { preserve = false; }
          }
          break;
        }
        if (preserve !== undefined || spaces.length) {
          if (preserve === undefined) { preserve = spaces[spaces.length-1].preserve; }
          spaces.push({name, preserve});
        }
      }

      let endsWithBreak = false, includedBreak = false;
      let listBlock = '', terminalBreak = false, afterListParagraph = false;
      function flush(force) {
        // A final break in an inline list item holds the item open. It
        // does not supply an extra native separator before the next label.
        if (terminalBreak) { parts.pop(); terminalBreak = false; }
        if (lineOpen || force) {
          includedBreak = endsWithBreak && !force;
          if (!includedBreak) { parts.push('\\n'); }
        }
        lineOpen = pendingSpace = marker = endsWithBreak = false;
        listBlock = '';
      }

      // Collapse markup indentation before decoding character references.
      // Keep explicit breaks and user-authored spaces, even next to a symbol.
      function append(end) {
        if (skip || end === start) { return; }
        let raw = html.slice(start, end).replace(/\\r\\n?/g, '\\n');
        let trailingBreak = false;
        const preserve = spaces && spaces.length && spaces[spaces.length-1].preserve;
        if (afterListParagraph && !pre && !preserve && /^[\\t \\n]+$/.test(raw)) { return; }
        if (!pre && !preserve && raw.includes('\\n')) {
          trailingBreak = /\\n[\\t ]*$/.test(raw);
          raw = raw.replace(/[\\t \\n]+/g, (all, at) => {
            if (!all.includes('\\n')) { return all; }
            if (!at && (!lineOpen || marker || pendingSpace || parts[parts.length-1].endsWith(' '))) { return ''; }
            return at + all.length === raw.length ? '' : ' ';
          });
        }
        if (raw) {
          const text = decodeEntities(raw);
          if (pendingSpace && lineOpen && !text.startsWith(' ') && !parts[parts.length-1].endsWith(' ')) {
            parts.push(' ');
          }
          if (inline) { inline.mark(parts.length); }
          parts.push(text);
          terminalBreak = false;
          endsWithBreak = !pre && preserve && text.endsWith('\\n');
          lineOpen = true;
          marker = false;
        }
        pendingSpace = trailingBreak && lineOpen;
      }

      // Include the visible marker when comparing lists. Notes may translate
      // a list into ordinary paragraphs, but must retain bullets or numbers.
      function listNumber(tag, attribute, fallback) {
        const attrs = /"[^"]*"|'[^']*'|\\s(start|value)\\s*=\\s*(?:"([^"]*)"|'([^']*)'|([^\\s>]+))/gi;
        let attr;
        while ((attr = attrs.exec(tag))) {
          if (!attr[1] || attr[1].toLowerCase() !== attribute) { continue; }
          const value = decodeEntities(attr[2] || attr[3] || attr[4] || '').trim();
          if (!/^[+-]?\\d+$/.test(value)) { break; }
          const number = Number(value);
          if (!Number.isSafeInteger(number)) { throw new Error('无法核对列表编号'); }
          return number;
        }
        return fallback;
      }

      // An implicit reversed start equals the number of direct items. Leave
      // the label slots in place until the list closes, so nested lists and
      // inline ranges need neither a second parse nor index adjustments.
      function numberedLabel(list, tag, continuation = false) {
        if (tag) { list.count++; }
        const number = tag ? listNumber(tag, 'value', list.next) : list.next;
        if (number == null) {
          list.pending.push({ index: parts.length, continuation });
          parts.push('');
        } else {
          if (!Number.isSafeInteger(number)) { throw new Error('无法核对列表编号'); }
          parts.push(label(number, continuation));
          list.next = number + list.step;
        }
      }

      function label(number, continuation) {
        return nativeLayout ? (continuation ? '\\n\\t' : '\\t') + number + '\\t' : number + '. ';
      }

      function finishList(list) {
        if (!list || typeof list === 'string' || !list.pending.length) { return; }
        let number = list.count;
        for (const slot of list.pending) { parts[slot.index] = label(number--, slot.continuation); }
      }

      while ((found = tags.exec(html))) {
        append(found.index);
        start = tags.lastIndex;
        const tag = found[0];
        const match = /^<(\\/?)([a-z0-9]+)(?=[\\s/>])/i.exec(tag);
        if (!match) { continue; }
        const name = match[2].toLowerCase(), close = !!match[1], single = /\\/\\s*>$/.test(tag);
        if (name === 'script' || name === 'head' || name === 'style') {
          if (!single) { skip = Math.max(0, skip + (close ? -1 : 1)); }
          continue;
        }
        if (skip) { continue; }
        if (name === 'hr') {
          if (inline && !close) { inline.runs.push({index: parts.length, rule: true}); }
          continue;
        }
        if (spaces && !single && name !== 'br') { trackSpaces(name, tag, close); }
        if (inline && !single && name !== 'br') { inline.tag(name, tag, close); }
        const paragraph = name === 'div' || name === 'p';
        const continuation = afterListParagraph && paragraph && !close && !single && !lineOpen;
        afterListParagraph = paragraph && close && (listBlock === 'div' || listBlock === 'p');
        if (name === 'br') {
          // AppKit can turn source indentation before a break into one space.
          if (nativeLayout && pendingSpace && lineOpen && !parts[parts.length - 1].endsWith(' ')) {
            parts.push(' ');
          }
          if (notesSubmission && listBlock === 'item') {
            parts.push('\\u2028');
            pendingSpace = endsWithBreak = false;
            marker = true;
            continue;
          }
          if (nativeLayout && listBlock) {
            const i = lists.length - 1;
            if (i >= 0 && (listBlock === 'div' || listBlock === 'quote')) {
              if (typeof lists[i] === 'string') { parts.push('\\n\\t' + lists[i] + '\\t'); }
              else { numberedLabel(lists[i], null, true); }
            } else {
              parts.push('\\u2028');
              terminalBreak = listBlock === 'item';
            }
            pendingSpace = endsWithBreak = false;
            marker = true;
            continue;
          }
          const block = listBlock;
          flush(true);
          if (block === 'div' || block === 'p') { listBlock = block; }
          continue;
        }
        if (continuation) {
          // AppKit separates sibling paragraphs inside one <li> with U+2028.
          if (nativeLayout && !includedBreak) { parts[parts.length - 1] = '\\u2028'; }
          listBlock = name;
          marker = lineOpen = true;
        } else if (paragraph) {
          if (!close && !single && marker && listBlock === 'item') { listBlock = name; }
          if (name === 'div' && !single) {
            if (!close && marker && listBlock === 'quote') { listBlock = 'quoteParagraph'; }
            if (nativeLayout && close && !marker && listBlock === 'quoteParagraph') { parts.push('\\u2028'); }
          }
          if (close || (!single && !marker)) { flush(false); }
        } else if (name === 'blockquote' || /^h[1-6]$/.test(name)) {
          if (!close && !single && marker) { listBlock = name === 'blockquote' ? 'quote' : 'heading'; }
          else { flush(false); }
          if (inline && name === 'blockquote' && !single) {
            quoteDepth += close ? -1 : 1;
            if (quoteDepth < 0) { throw new Error('无法核对引用边界'); }
            if (quoteDepth === (close ? 0 : 1)) {
              inline.runs.push({index: parts.length, quote: !close});
            }
          }
        } else if (name === 'pre' && !single) {
          flush(false);
          pre = Math.max(0, pre + (close ? -1 : 1));
        } else if ((name === 'ol' || name === 'ul') && !single) {
          flush(false);
          if (close) { finishList(lists.pop()); }
          else if (name === 'ul') {
            const dash = listOptions(name, tag).dash;
            lists.push(dash ? dashLabel : nativeLayout && lists.length === 1 ? '◦' : '•');
          }
          else {
            const reversed = listOptions(name, tag).reversed;
            lists.push({ next: listNumber(tag, 'start', reversed ? null : 1),
                         step: reversed ? -1 : 1, count: 0, pending: [] });
          }
        } else if (name === 'li' && !single) {
          flush(false);
          if (!close) {
            const i = lists.length - 1;
            // Notes' plaintext can omit every generated label. Keep the
            // empty run so a blank item still counts as a separate line.
            if (omitListMarkers && i >= 0) { parts.push(''); }
            else if (i < 0) { parts.push('• '); }
            else if (typeof lists[i] === 'string') {
              if (inline && lists[i] === '–') { inline.markDash(parts.length); }
              parts.push(nativeLayout ? '\\t' + lists[i] + '\\t' : lists[i] + ' ');
            }
            else { numberedLabel(lists[i], tag); }
            if (i >= 0) { listBlock = 'item'; }
            marker = lineOpen = true;
          }
        }
      }
      append(html.length);
      if (quoteDepth) { throw new Error('无法核对引用边界'); }
      for (const list of lists) { finishList(list); }
      if (!lineOpen && !includedBreak) { parts.pop(); }
      return parts.join('').normalize('NFC');
    }

    // Match Swift's space padding convention. A real nonbreaking space in
    // the submitted text may not disappear, even in mixed indentation.
    function sameText(a, b) {
      if (a === b) { return true; }
      if (a.length !== b.length || !b.includes('\\u00a0')) { return false; }
      for (let i = 0; i < a.length; i++) {
        if (a[i] !== b[i] && !(a[i] === ' ' && b[i] === '\\u00a0')) { return false; }
      }
      return true;
    }

    // Compare two independently read representations. Never trim arbitrary
    // whitespace, ignore missing lines, or strip literal bullets and numbers.
    function agreesWithPlainText(html, rendered, plain, allowReferences, repairs = null, submittedHTML = null) {
      if (plain === rendered) { return true; }
      if (typeof plain !== 'string') { return false; }
      const text = plain.replace(/\\r\\n?/g, '\\n').normalize('NFC');
      function matches(candidate) {
        if (candidate.includes('\\r')) { candidate = candidate.replace(/\\r\\n?/g, '\\n'); }
        if (sameText(candidate, text) || (text.endsWith('\\n') && sameText(candidate + '\\n', text))) { return true; }
        return allowReferences && hasResidual.test(candidate) &&
               (matchesReferences(candidate, text, true) ||
                (text.endsWith('\\n') && matchesReferences(candidate, text.slice(0, -1), true)));
      }
      if (matches(rendered)) { return true; }
      // Only test whole-document projections. Never remove a bullet or
      // numeral from authored text, or mix visible and omitted labels.
      function matchesLayout(candidate, withoutMarkers = false) {
        if (repairs) {
          const edits = repairs.values();
          candidate = applyReferences(candidate, edits);
          if (!edits.next().done) { return false; }
        }
        // A typed "1. " cannot become an omitted system label.
        if (withoutMarkers && submittedHTML !== null && submittedHTML !== html &&
            !sameText(importedText(submittedHTML, false, true, text.includes('\\u2028')), candidate)) { return false; }
        return matches(candidate);
      }
      const list = /<li\\b/i.test(html);
      if ((list && text.includes('\\t')) || (text.includes(' ') && /[\\r\\n][\\t ]*<br\\b/i.test(html))) {
        if (matchesLayout(importedText(html, true))) { return true; }
      }
      if (!list) { return false; }
      if (matchesLayout(importedText(html, false, true), true)) { return true; }
      // Notes can expose an en dash as a bullet or a hyphen in plaintext.
      // Only vary generated labels of actual Apple-dash-list groups. The
      // HTML comparison above always uses the original structural markers.
      if (/<ul\\s/i.test(html)) {
        for (const label of ['•', '-']) {
          if (text.includes(label + ' ') &&
              matchesLayout(importedText(html, false, false, false, null, label))) { return true; }
          if (text.includes('\\t' + label + '\\t') &&
              matchesLayout(importedText(html, true, false, false, null, label))) { return true; }
        }
      }
      return false;
    }

    // Decode each reference exactly once, within its own text node.
    const entities = Object.freeze(\(HTMLCharacterReferences.json));
    function decodeEntities(text) {
      if (!text.includes('&')) { return text; }
      return text.replace(/&(#x[0-9a-f]{1,29}|#[0-9]{1,30}|[a-z][a-z0-9]{0,30});/gi, (all, key) => {
        if (key === 'nbsp') { return ' '; }
        if (key[0] !== '#') { return Object.prototype.hasOwnProperty.call(entities,key) ? entities[key] : all; }
        const point = key[1].toLowerCase() === 'x' ? parseInt(key.slice(2), 16) : Number(key.slice(1));
        return point > 0 && point <= 0x10ffff && !(point >= 0xd800 && point <= 0xdfff) ? String.fromCodePoint(point) : all;
      });
    }

    // A missing semicolon or an extra escaped ampersand can leave an
    // entity in a text node. Match only those tokens that explain the
    // difference. The independent plaintext read is required below.
    const residual = /\(HTMLCharacterReferences.residualPattern)/g;
    const hasResidual = new RegExp(residual.source);
    function matchesReferences(rendered, target, allowPadding = false, repairs = null) {
      if (!rendered.includes('&')) { return false; }
      let offset = 0;
      target = target.normalize('NFD');
      const repaired = rendered.normalize('NFD').replace(residual, (token, key, index) => {
        const at = index - offset;
        const edit = repairs && {token, value: token, index};
        if (edit) { repairs.push(edit); }
        if (target.startsWith(token, at)) { return token; }
        for (let n = key.length; n > 0; n--) {
          const ref = '&' + key.slice(0,n) + ';';
          const value = ref === '&nbsp;' && target[at] === '\\u00a0' ? '\\u00a0' : decodeEntities(ref);
          if (value === ref) { continue; }
          const normalized = value.normalize('NFD');
          if (!target.startsWith(normalized, at)) { continue; }
          const used = n === key.length ? token.length : n + 1;
          offset += used - normalized.length;
          const replacement = normalized + token.slice(used);
          if (edit) { edit.value = replacement; }
          return replacement;
        }
        return token;
      });
      const result = repaired.normalize('NFC'), expected = target.normalize('NFC');
      return allowPadding ? sameText(result, expected) : result === expected;
    }

    // Reuse the whole-document decision when a symbol in one place and
    // its literal spelling elsewhere share a token.
    function applyReferences(text, edits) {
      return text.normalize('NFD').replace(residual, token => {
        const edit = edits.next().value;
        if (!edit || edit.token !== token) { throw new Error('无法核对备忘录中的字符'); }
        return edit.value;
      }).normalize('NFC');
    }

    const notesEscape = /\(HTMLCharacterReferences.notesEscape)/g;
    const ambiguousTerminator = /\(HTMLCharacterReferences.ambiguousPattern)/;
    function confirmedHTML(html, plain) {
      html = notesBreaks(html, plain);
      if (typeof plain !== 'string' || !plain.includes(';') || !ambiguousTerminator.test(html)) { return html; }
      const tags = new RegExp(markup.source, 'g');
      let start = 0, candidate = '', found;
      while ((found = tags.exec(html))) {
        candidate += html.slice(start, found.index).replace(notesEscape, '$&;') + found[0];
        start = tags.lastIndex;
      }
      candidate += html.slice(start).replace(notesEscape, '$&;');
      return candidate !== html && agreesWithPlainText(candidate, importedText(candidate), plain, false)
        ? candidate : html;
    }
    function matchesNotesBody(html, plain) {
      const checked = confirmedHTML(html, plain);
      return agreesWithPlainText(checked, importedText(checked), plain, true);
    }

    \(inlineReadback)

    // Notes fills the empty path of an HTTP(S) URL with "/" and
    // removes the default port. Never normalize the label or URL suffix.
    function sameDestination(original, saved) {
      if (original === saved) { return true; }
      const parts = /^(https?):\\/\\/([a-zA-Z0-9.-]+)(:[0-9]+)?([?#][^\\s]*)?$/.exec(original);
      if (!parts) { return false; }
      const port = parts[3] || '';
      const standard = parts[1] === 'https' ? ':443' : ':80';
      return saved === parts[1] + '://' + parts[2] + (port === standard ? '' : port) + '/' + (parts[4] || '');
    }

    function confirmSavedBody(note, expected, allowLocalQuoteFallback = false, previousHTML = null) {
      const saved = note.body();
      const modifiedAtMs = safeDateMs(note.modificationDate());
      if (modifiedAtMs <= 0 || typeof saved !== 'string' || hasProtectedComplexMarkup(saved) ||
          (saved !== expected && hasProtectedComplexMarkup(expected))) {
        throw new Error('STICKYNOTE_ERR_READBACK[unverified]');
      }
      const plain = note.plaintext();
      const checked = confirmedHTML(saved, plain);
      const checkInline = checked !== expected &&
        (inlineTag.test(expected) || rangeTag.test(expected) || rangeTag.test(checked));
      const before = checkInline ? new InlineReadback() : null, after = checkInline ? new InlineReadback() : null;
      const submitted = importedText(expected, false, false,
          typeof plain === 'string' && plain.includes('\\u2028') && checked.endsWith('\\n') && checked.includes('<li>'), before);
      const rendered = checked === expected ? submitted : importedText(checked, false, false, false, after);
      const ambiguous = !sameText(submitted, rendered);
      const repairs = ambiguous ? [] : null;
      if (ambiguous && !matchesReferences(rendered, submitted, false, repairs)) {
        throw new Error('STICKYNOTE_ERR_READBACK[content]');
      }
      const quoteFlattened = checkInline && verifyInline(before, after, submitted, repairs, allowLocalQuoteFallback, previousHTML);
      // The third value must agree with the original submission. Comparing
      // just the two returned fields could bless an unintended entity repair.
      if (!agreesWithPlainText(checked, submitted, plain, false, repairs, expected)) {
        throw new Error('STICKYNOTE_ERR_READBACK[plainText]');
      }
      if (note.plaintext() !== plain || note.body() !== saved) {
        throw new Error('STICKYNOTE_ERR_READBACK[changed]');
      }
      // In particular Notes supplies its own trailing newline. A client
      // cannot reconstruct this value by joining its input paragraphs.
      return { htmlBody: saved, modifiedAtMs: modifiedAtMs, plainText: plain, quoteFlattened };
    }

    function baselineMatches(note, payload, deleting = false) {
      const html = payload.expectedHTMLBody;
      if (html === undefined) { return payload.expectedPlainText === undefined; }
      const plain = note.plaintext();
      if (typeof plain !== 'string' ||
          (payload.expectedPlainText !== undefined && plain !== payload.expectedPlainText)) { return false; }
      // A reviewed attachment or table can have a different text projection.
      // Deletion still requires the exact pair returned for that review.
      if (deleting && (hasProtectedComplexMarkup(html) || note.attachments.length > 0)) {
        if (payload.expectedPlainText === undefined) { return false; }
      } else {
        if ((payload.expectedPlainText === undefined && (ambiguousTerminator.test(html) || hasResidual.test(importedText(html)) ||
              /[\\u2028\\u2029]/.test(plain))) ||
            !matchesNotesBody(html, plain)) { return false; }
      }
      if (!deleting) { requireEditableNote(note, payload); }
      verifyNote(note, payload);
      return note.plaintext() === plain && note.body() === html;
    }

    function requireEditableNote(note, payload) {
      if (readLock(note)) {
        throw new Error('STICKYNOTE_ERR_LOCKED[' + payload.noteID + ']');
      }
      const attachmentCount = note.attachments.length;
      if (!Number.isFinite(attachmentCount) || attachmentCount !== 0) {
        throw new Error('STICKYNOTE_ERR_HAS_ATTACHMENTS[' + payload.noteID + ']');
      }
    }

    function writeVerifiedBody(note, payload) {
      verifyNote(note, payload);
      requireEditableNote(note, payload);
      // Apple Events can give two different versions the same modification second.
      // Compare the original Notes HTML, never a re-encoding of the editor contents.
      if (hasProtectedComplexMarkup(payload.expectedHTMLBody, true)) {
        throw new Error('STICKYNOTE_ERR_HAS_ATTACHMENTS[' + payload.noteID + ']');
      }
      verifyNote(note, payload);
      const existingBody = note.body();
      const remoteMs = safeDateMs(note.modificationDate());
      if (!remoteMs || typeof existingBody !== 'string' || typeof payload.expectedHTMLBody !== 'string') {
        throw new Error('无法核对备忘录原文');
      }
      if (remoteMs !== payload.expectedModifiedAtMs || existingBody !== payload.expectedHTMLBody) {
        throw new Error('STICKYNOTE_ERR_CONFLICT[' + payload.noteID + '|' + remoteMs + ']');
      }
      const submitted = bodyForNotes(payload.htmlBody);
      // Verify the intended visible edit independently of the generated HTML.
      // A comment or attribute can hide an addition from the importer and
      // still pass an ordinary HTML-to-readback comparison.
      if (payload.expectedAppendText !== undefined &&
          !sameText(payload.expectedAppendText.normalize('NFC'), importedText(payload.htmlBody))) {
        throw new Error('无法确认追加后的正文，未写入备忘录。');
      }
      // Check identity and permissions again between the two body reads.
      if (!baselineMatches(note, payload)) {
        throw new Error('STICKYNOTE_ERR_CONFLICT[' + payload.noteID + '|' + remoteMs + ']');
      }
      note.body = submitted;
      const revision = confirmSavedBody(note, submitted, payload.allowLocalQuoteFallback, existingBody);
      verifyNote(note, payload);
      // Notes can publish the new body before its modification date. Only
      // reconcile that gap inside this write, never on the following edit.
      // A title toggled back to body before the debounce can write the
      // identical HTML and still advance the Notes modification date.
      if (revision.modifiedAtMs === remoteMs) {
        const settled = safeDateMs(note.modificationDate());
        if (settled !== remoteMs) {
          requireEditableNote(note, payload);
          if (settled < remoteMs || note.plaintext() !== revision.plainText ||
              note.body() !== revision.htmlBody || safeDateMs(note.modificationDate()) !== settled) {
            throw new Error('STICKYNOTE_ERR_READBACK[changed]');
          }
          verifyNote(note, payload);
          revision.modifiedAtMs = settled;
        }
      }
      return revision;
    }

    function extractSnippet(plainText) {
      if (!plainText) { return ''; }
      const text = String(plainText);
      const len = text.length;
      let pos = 0;
      let foundFirst = false;
      let snippet = '';
      while (pos < len) {
        let end = text.indexOf('\\n', pos);
        if (end === -1) { end = len; }
        const line = text.slice(pos, end).trim();
        pos = end + 1;
        if (!line) { continue; }
        if (!foundFirst) {
          foundFirst = true;
          continue;
        }
        snippet = snippet ? (snippet + ' ' + line) : line;
        if (snippet.length >= 140) {
          // Avoid generating an unpaired UTF-16 surrogate in the JSON reply.
          const end = snippet.charCodeAt(139);
          return snippet.slice(0, end >= 0xd800 && end <= 0xdbff ? 139 : 140);
        }
      }
      return snippet;
    }

    function safeDateMs(dateValue) {
      try {
        if (dateValue && typeof dateValue.getTime === 'function') {
          const ms = dateValue.getTime();
          if (Number.isFinite(ms)) { return ms; }
        }
      } catch (e) {}
      return 0;
    }

    const complexTags = new Set([
      'table', 'img', 'object', 'iframe', 'svg', 'canvas',
      'audio', 'video', 'embed', 'attachment', 'input'
    ]);

    const checklistClasses = new Set([
      'apple-todo-list', 'apple-todo-list-item', 'apple-checklist', 'apple-checklist-item'
    ]);

    \(systemHeadingGuard)
    // Keep replacement checks aligned with ContentSafetyInspector.Structure.
    // These restrictions must not interfere with reading or archiving originals.
    const editableTags = new Set('\(ContentSafetyInspector.textTags.sorted().joined(separator: " ")) font'.split(' '));
    const linkSchemes = new Set('\(ContentSafetyInspector.allowedLinkSchemes.sorted().joined(separator: " "))'.split(' '));
    const fallbackFaces = new Set('\(ContentSafetyInspector.fallbackFaces.joined(separator: " "))'.split(' '));

    function supportedStyle(tag, css, stack, dash) {
      for (const declaration of styleDeclarations(css.toLowerCase())) {
        if (!declaration.trim()) { continue; }
        const pair = declaration.split(':');
        if (pair.length !== 2) { return false; }
        const key = pair[0].trim(), value = pair[1].replace(/!\\s*important\\s*$/, '').trim();
        if (key === 'font-weight' && /^(bold|700)$/.test(value)) { continue; }
        if (key === 'font-weight' && !stack.includes('h1') && !stack.includes('h2') &&
            /^(normal|400)$/.test(value)) { continue; }
        if (key === 'font-style' && /^(normal|italic)$/.test(value)) { continue; }
        if (key === 'white-space' && /^(normal|pre-wrap)$/.test(value)) { continue; }
        if ((key === 'list-style' || key === 'list-style-type') && !dash && /^(ol|ul|li)$/.test(tag) &&
            /^(disc|decimal)$/.test(value)) { continue; }
        if ((key === 'text-decoration' || key === 'text-decoration-line') &&
            !(value === 'none' && stack.includes('a')) && /^(none|underline(\\s+line-through)?|line-through(\\s+underline)?)$/.test(value)) { continue; }
        return false;
      }
      return true;
    }

    function hasProtectedAttributes(tag, attrs, updating, stack, dash) {
      const attributes = tagAttributes(), seen = new Set();
      let attr;
      while ((attr = attributes.exec(attrs))) {
        const name = attr[1].toLowerCase();
        if (name === 'data-checked' || name === 'aria-checked') { return true; }
        if (!updating && name !== 'class' && name !== 'role') { continue; }
        const value = decodeEntities(attr[2] || attr[3] || attr[4] || '');
        if (!updating) {
          const tokens = value.toLowerCase().split(/\\s+/);
          if (name === 'role' ? tokens.includes('checkbox') : tokens.some(token => checklistClasses.has(token))) {
            return true;
          }
          continue;
        }
        if (seen.has(name) || (attributes.lastIndex < attrs.length && !/[\\s/]/.test(attrs[attributes.lastIndex]))) { return true; }
        seen.add(name);
        if (name === 'title') { continue; }
        if (name === 'charset' && tag === 'meta' && value.toLowerCase() === 'utf-8') { continue; }
        if (name === 'class' && tag === 'ul' && value.toLowerCase().trim() === 'apple-dash-list') { continue; }
        if (name === 'start' && tag === 'ol' && value === '1') { continue; }
        if (name === 'type' && !dash && /^(ol|ul|li)$/.test(tag)) { continue; }
        if (name === 'href' && tag === 'a' && value.includes(':') &&
            linkSchemes.has(value.trim().split(':', 1)[0].toLowerCase())) { continue; }
        if (name === 'face' && tag === 'font' && fallbackFaces.has(value)) { continue; }
        if (name === 'style' && supportedStyle(tag, value, stack, dash)) { continue; }
        return true;
      }
      return updating && ((tag === 'a' && !seen.has('href')) ||
        (tag === 'font' && (!seen.has('face') || seen.size !== 1)));
    }

    // Lists must still pass plaintext checks when reading. Editing a
    // nested list would flatten it, so reject that only on replacement.
    function hasProtectedComplexMarkup(html, updating = false) {
      let insideList = '', dash = false, lastWasOrdered = false, inHeading = false;
      let itemStart = -1, wrapper = '';
      const stack = [];
      if (!html) { return false; }
      const text = String(html);
      if (!updating && !/<(?!\\/?div>)/.test(text)) { return false; }
      let i = 0;
      while (i < text.length) {
        const open = text.indexOf('<', i);
        if (open === -1) { break; }
        const inListRoot = insideList && stack[stack.length - 1] === insideList;
        if ((inListRoot || lastWasOrdered) && /[^ \\t\\r\\n\\f]/.test(text.slice(i, open))) {
          if (inListRoot) { return true; }
          lastWasOrdered = false;
        }
        if (text.startsWith('<!--', open)) {
          const commentEnd = text.indexOf('-->', open + 4);
          if (commentEnd === -1) { return true; }
          i = commentEnd + 3;
          continue;
        }
        let close = open + 1;
        let quote = '';
        let expectsValue = false;
        while (close < text.length) {
          const ch = text[close];
          if (quote) {
            if (ch === quote) { quote = ''; }
          } else if (expectsValue && (ch === '"' || ch === "'")) {
            quote = ch;
            expectsValue = false;
          } else if (ch === '>' || ch === '<') {
            break;
          } else if (!/\\s/.test(ch)) {
            expectsValue = ch === '=';
          }
          close++;
        }
        if (close >= text.length) { return true; }
        // A literal comparison in text must not consume the next real tag.
        if (text[close] === '<') { i = close; continue; }
        const rawTag = text.slice(open + 1, close).trim();
        i = close + 1;
        if (!rawTag || rawTag[0] === '!' || rawTag[0] === '?') { continue; }
        if (rawTag[0] === '/') {
          if (updating) {
            const closed = rawTag.slice(1).trim().toLowerCase();
            if (closed !== stack.pop()) { return true; }
            if (closed === 'ol' || closed === 'ul') {
              lastWasOrdered = closed === 'ol';
              insideList = ''; dash = false;
            }
            if (closed === 'li') { itemStart = -1; }
            if (closed === 'h1' || closed === 'h2') { inHeading = false; }
            if (wrapper && closed === wrapper) {
              if (!text.startsWith('</li>', i)) { return true; }
              wrapper = '';
            }
          }
          continue;
        }
        const splitMatch = rawTag.match(/^([^\\s/]+)([\\s\\S]*)$/);
        if (!splitMatch) { continue; }
        const tagName = splitMatch[1].toLowerCase(), attrs = splitMatch[2];
        if (complexTags.has(tagName)) { return true; }
        if (updating) {
          if (!editableTags.has(tagName) || (attrs.startsWith('/') && tagName !== 'br' && tagName !== 'meta')) { return true; }
          if (tagName === 'a' && stack.includes('a')) { return true; }
          if (inListRoot && tagName !== 'li') { return true; }
          if (tagName === 'br') { lastWasOrdered = false; }
          if (tagName === 'div' || tagName === 'p') {
            if (itemStart >= 0) {
              if (open !== itemStart || stack[stack.length - 1] !== 'li' || attrs) { return true; }
              wrapper = tagName;
            }
            if (text.startsWith('<div><b>', open)) {
              const end = systemHeadingEnd(text, i);
              if (end) {
                if (insideList || inHeading) { return true; }
                i = end;
                lastWasOrdered = false;
              }
            }
          }
          if (tagName === 'ol' || tagName === 'ul' || tagName === 'li') {
            const list = listOptions(tagName, rawTag, insideList);
            if (list.signature) { return true; }
            if (tagName === 'li') {
              if (!inListRoot) { return true; }
              itemStart = i;
            } else {
              if (insideList || inHeading || (tagName === 'ol' && lastWasOrdered)) { return true; }
              lastWasOrdered = false;
              insideList = tagName;
              dash = list.dash;
            }
          }
          if (tagName === 'h1' || tagName === 'h2') {
            if (insideList || inHeading) { return true; }
            inHeading = true;
          }
          if (tagName !== 'br' && tagName !== 'meta') { stack.push(tagName); }
        }
        if ((attrs || tagName === 'a' || tagName === 'font') &&
            hasProtectedAttributes(tagName, attrs, updating, stack, dash)) { return true; }
      }
      return stack.length !== 0;
    }
    """

    /// The production client uses one persistent worker for all operations.
    static let persistentNotesWorker = """
    \(preamble)
    const notesApp = Application('com.apple.Notes');
    let _folderCache = Object.create(null);

    function requireFolder(targetId) {
      const cached = _folderCache[targetId];
      if (cached) {
        try {
          if (cached.id() === targetId && !isTrashFolderName(cached.name())) {
            return cached;
          }
        } catch (e) {}
        delete _folderCache[targetId];
      }
      const resolved = findFolderById(notesApp, targetId);
      if (!resolved) { throw new Error('STICKYNOTE_ERR_FOLDER_NOT_FOUND[' + targetId + ']'); }
      _folderCache[targetId] = resolved;
      return resolved;
    }

    function handleFetchFolders() {
      const results = [];
      const seenFolderIds = new Set();
      const verifiedFolders = Object.create(null);

      function identifiers(items) {
        if (!Array.isArray(items)) { incompleteFolder(); }
        return items.map(item => item.id());
      }
      function checkMembership(before, after) {
        if (!Array.isArray(after) || after.length !== before.length ||
            before.some((id, i) => typeof id !== 'string' || !id || id !== after[i])) {
          incompleteFolder();
        }
      }

      function collectFolders(folders, accountName, defaultFolderId, prefix) {
        for (let i = 0; i < folders.length; i++) {
          const folder = folders[i];
          const id = folder.id();
          if (typeof id !== 'string' || !id) { incompleteFolder(); }
          if (seenFolderIds.has(id)) { continue; }
          const name = folder.name();
          if (isTrashFolderName(name)) { continue; }
          seenFolderIds.add(id);
          verifiedFolders[id] = folder;
          const displayName = prefix ? (prefix + ' / ' + name) : name;
          let count = 0;
          try { count = folder.notes.length; } catch (e) {}
          results.push({
            id: id,
            name: displayName,
            accountName: accountName,
            isDefault: id === defaultFolderId,
            noteCount: count
          });
          const children = folder.folders();
          if (!Array.isArray(children)) { incompleteFolder(); }
          if (children.length > 0) {
            collectFolders(children, accountName, defaultFolderId, displayName);
          }
        }
      }

      const accounts = notesApp.accounts();
      const accountIds = identifiers(accounts);
      for (let i = 0; i < accounts.length; i++) {
        const account = accounts[i];
        const accountId = accountIds[i];
        let accountName = '';
        let defaultFolderId = '';
        try { accountName = account.name(); } catch (e) {}
        try { defaultFolderId = account.defaultFolder().id(); } catch (e) {}

        const allFolders = account.folders();
        if (!Array.isArray(allFolders)) { incompleteFolder(); }
        let bulkIds;
        try { bulkIds = account.folders.id(); } catch (e) {}
        const bulk = Array.isArray(bulkIds);
        const allFolderIds = bulk ? bulkIds : identifiers(allFolders);
        if (allFolderIds.length !== allFolders.length) { incompleteFolder(); }
        const topLevelFolders = [];
        for (let j = 0; j < allFolders.length; j++) {
          const f = allFolders[j];
          try {
            const containerId = f.container().id();
            if (!accountId || containerId === accountId) {
              topLevelFolders.push(f);
            }
          } catch (e) {
            topLevelFolders.push(f);
          }
        }
        collectFolders(topLevelFolders, accountName, defaultFolderId, '');
        const remaining = allFolders.filter((_, j) => !seenFolderIds.has(allFolderIds[j]));
        collectFolders(remaining, accountName, defaultFolderId, '');
        checkMembership(allFolderIds, bulk ? account.folders.id() : identifiers(account.folders()));
      }
      checkMembership(accountIds, identifiers(notesApp.accounts()));
      // Publish object references only after the entire snapshot was verified.
      _folderCache = verifiedFolders;
      return results;
    }

    // The store treats a missing identifier as a deletion. A torn Apple Event
    // snapshot must fail the whole poll instead of publishing partial membership.
    function incompleteFolder() {
      throw new Error('备忘录列表读取不完整，请重新同步');
    }

    // Only return digests to the listing. Neither a snippet nor a modification
    // date can distinguish same-second edits to formatting alone.
    let hasTextDigest = false;
    function listedTextDigest(text) {
      if (typeof text !== 'string') { return null; }
      try {
        if (!hasTextDigest) {
          ObjC.bindFunction('CC_SHA256', ['void *', ['void *', 'unsigned int', 'void *']]);
          hasTextDigest = true;
        }
        const bytes = $(text).dataUsingEncoding($.NSUTF8StringEncoding);
        if (bytes.length > 0xffffffff) { return null; }
        const result = $.NSMutableData.dataWithLength(32);
        $.CC_SHA256(bytes.bytes, bytes.length, result.mutableBytes);
        return ObjC.unwrap(result.base64EncodedStringWithOptions(0));
      } catch (e) {
        // Keep the row available. Without evidence, deletion requires opening it.
        return null;
      }
    }

    function readFolderRows(payload, summaries) {
      const folder = requireFolder(payload.folderID);
      const count = folder.notes.length;
      if (!Number.isSafeInteger(count) || count < 0) { incompleteFolder(); }
      const rows = summaries ? [] : Object.create(null);
      if (count === 0) {
        const list = folder.notes();
        if (!Array.isArray(list) || list.length !== 0 || folder.id() !== payload.folderID) { incompleteFolder(); }
        return rows;
      }

      let ids, dates, names, created, locked, plain, html;
      let bulk = false;
      try {
        ids = folder.notes.id();
        dates = folder.notes.modificationDate();
        if (summaries) {
          names = folder.notes.name();
          created = folder.notes.creationDate();
          locked = folder.notes.passwordProtected();
        }
        const columns = summaries ? [ids, dates, names, created, locked] : [ids, dates];
        bulk = columns.every(column => Array.isArray(column) && column.length === count);
      } catch (e) {}

      if (bulk && summaries) {
        try {
          const values = folder.notes.plaintext();
          if (Array.isArray(values) && values.length === count) { plain = values; }
          // One optional bulk read for small folders only. Never fetch HTML
          // per row or during polling. Other listings require review on delete.
          if (plain && count <= 32 && locked.every(value => value === false) &&
              plain.every(text => typeof text === 'string') &&
              plain.reduce((total, text) => total + text.length, 0) <= 256 * 1024) {
            const bodies = folder.notes.body();
            if (Array.isArray(bodies) && bodies.length === count) { html = bodies; }
          }
        } catch (e) {}
      }

      // Some accounts don't support bulk properties. Never skip a failed row.
      const notes = bulk ? null : folder.notes();
      if (!bulk && (!Array.isArray(notes) || notes.length !== count)) { incompleteFolder(); }
      if (!bulk) { ids = notes.map(note => note.id()); }
      const seen = new Set();
      for (let i = 0; i < count; i++) {
        const note = bulk ? null : notes[i];
        const id = ids[i];
        if (typeof id !== 'string' || !id || seen.has(id)) { incompleteFolder(); }
        seen.add(id);
        const modified = safeDateMs(bulk ? dates[i] : note.modificationDate());
        if (!summaries) {
          rows[id] = modified;
          continue;
        }
        const isLocked = bulk ? locked[i] : readLock(note);
        if (typeof isLocked !== 'boolean') { incompleteFolder(); }
        let text = null;
        if (!isLocked) {
          if (plain) {
            text = plain[i];
          } else {
            // A failed optional snippet must not hide an otherwise valid note.
            try { text = (note || notesApp.notes.byId(id)).plaintext(); } catch (e) {}
          }
        }
        rows.push({
          id: id, folderID: payload.folderID, title: String((bulk ? names[i] : note.name()) || ''),
          snippet: extractSnippet(text), isLocked: isLocked, listedTextDigest: listedTextDigest(text),
          listedHTMLDigest: html ? listedTextDigest(html[i]) : null,
          createdAtMs: safeDateMs(bulk ? created[i] : note.creationDate()), modifiedAtMs: modified
        });
      }

      // Even a fallback object specifier can resolve by position while iCloud
      // is moving a folder or a note. Reject the whole snapshot in that case.
      const finalIds = bulk ? folder.notes.id() : folder.notes().map(note => note.id());
      if (!Array.isArray(finalIds) || finalIds.length !== count ||
          finalIds.some((id, i) => id !== ids[i]) || folder.id() !== payload.folderID) { incompleteFolder(); }
      return rows;
    }

    function requireNote(id) {
      const note = findNoteById(notesApp, id);
      if (!note) { throw new Error('STICKYNOTE_ERR_NOTE_NOT_FOUND[' + id + ']'); }
      return note;
    }

    function handleFetchNoteContent(payload) {
      const note = requireNote(payload.noteID);
      return readNoteContent(note, payload);
    }

    function handleFetchNoteModifiedDates(payload) {
      const ids = Array.isArray(payload.noteIDs) ? payload.noteIDs : [];
      const results = {};
      for (let i = 0; i < ids.length; i++) {
        const id = String(ids[i]);
        try {
          const note = findNoteById(notesApp, id);
          if (note) {
            results[id] = safeDateMs(note.modificationDate());
          }
        } catch (e) {}
      }
      return results;
    }

    function handleCreateNote(payload) {
      const folder = requireFolder(payload.folderID);
      if (folder.id() !== payload.folderID) { incompleteFolder(); }
      const submitted = bodyForNotes(payload.htmlBody);
      const created = notesApp.make({
        new: 'note',
        at: folder,
        withProperties: { body: submitted }
      });
      const createdID = created.id();
      if (typeof createdID !== 'string' || !createdID) { throw new Error('无法确认新建备忘录的标识'); }
      const identity = { noteID: createdID, folderID: payload.folderID };
      verifyNote(created, identity);
      const revision = confirmSavedBody(created, submitted, payload.allowLocalQuoteFallback);
      const modifiedAtMs = revision.modifiedAtMs;
      let title = '';
      if (payload.htmlBody && payload.htmlBody !== '<div><br></div>') {
        try { title = String(created.name() || ''); } catch (e) {}
      }
      verifyNote(created, identity);
      return {
        id: createdID,
        htmlBody: revision.htmlBody,
        plainText: revision.plainText,
        quoteFlattened: revision.quoteFlattened,
        folderID: payload.folderID,
        title: title,
        snippet: extractSnippet(revision.plainText),
        createdAtMs: modifiedAtMs,
        modifiedAtMs: modifiedAtMs,
        isLocked: false
      };
    }

    function handleUpdateNoteBody(payload) {
      const note = requireNote(payload.noteID);
      return writeVerifiedBody(note, payload);
    }

    function handleDeleteNote(payload) {
      const note = requireNote(payload.noteID);
      verifyNote(note, payload);
      const remoteMs = safeDateMs(note.modificationDate());
      // A concealed body may be skipped only for an explicitly reviewed
      // locked note. Empty unlocked bodies still require both content reads.
      const locked = readLock(note);
      if (!payload.folderID || remoteMs <= 0 || remoteMs !== payload.expectedModifiedAtMs ||
          locked !== payload.expectedLocked ||
          (locked ? payload.expectedHTMLBody !== undefined || payload.expectedPlainText !== undefined
                  : typeof payload.expectedHTMLBody !== 'string' || note.body() !== payload.expectedHTMLBody) ||
          !baselineMatches(note, payload, true) ||
          readLock(note) !== locked || safeDateMs(note.modificationDate()) !== remoteMs) {
        throw new Error('STICKYNOTE_ERR_CONFLICT[' + payload.noteID + '|' + remoteMs + ']');
      }
      verifyNote(note, payload);
      notesApp.delete(note);
      if (findNoteById(notesApp, payload.noteID)) {
        throw new Error('未能确认删除结果，请在备忘录中核对。');
      }
      return true;
    }

    function handleMoveNote(payload) {
      const note = requireNote(payload.noteID);
      const targetFolder = requireFolder(payload.destinationFolderID);
      verifyNote(note, payload);
      if (targetFolder.id() !== payload.destinationFolderID) { incompleteFolder(); }
      notesApp.move(note, { to: targetFolder });
      const moved = findNoteById(notesApp, payload.noteID);
      if (!moved || moved.id() !== payload.noteID || moved.container().id() !== payload.destinationFolderID) {
        throw new Error('未能确认归档位置，请在备忘录中核对。');
      }
      return true;
    }

    function handleOpenInNotesApp(payload) {
      const note = requireNote(payload.noteID);
      notesApp.activate();
      notesApp.show(note);
      return true;
    }

    const _handlers = {
      fetchFolders: handleFetchFolders,
      fetchFolderNoteStates: payload => readFolderRows(payload, false),
      fetchNoteSummaries: payload => readFolderRows(payload, true),
      fetchNoteContent: handleFetchNoteContent,
      fetchNoteModifiedDates: handleFetchNoteModifiedDates,
      createNote: handleCreateNote,
      updateNoteBody: handleUpdateNoteBody,
      deleteNote: handleDeleteNote,
      moveNote: handleMoveNote,
      openInNotesApp: handleOpenInNotesApp
    };

    const _stdin = $.NSFileHandle.fileHandleWithStandardInput;
    const _stdout = $.NSFileHandle.fileHandleWithStandardOutput;
    const _newlineData = $('\\n').dataUsingEncoding($.NSUTF8StringEncoding);
    const _inputBuffer = $.NSMutableData.alloc.init;
    let _scanned = 0;

    function _writeResponse(obj) {
      const line = JSON.stringify(obj) + '\\n';
      const data = $(line).dataUsingEncoding($.NSUTF8StringEncoding);
      if (data && !data.isNil()) {
        _stdout.writeData(data);
      }
    }

    while (true) {
      const chunk = _stdin.availableData;
      if (!chunk || chunk.isNil() || Number(chunk.length) === 0) {
        break;
      }
      _inputBuffer.appendData(chunk);
      while (true) {
        const totalLen = Number(_inputBuffer.length);
        if (totalLen === 0) { break; }
        const range = _inputBuffer.rangeOfDataOptionsRange(_newlineData, 0, $.NSMakeRange(_scanned, totalLen - _scanned));
        const nlPos = Number(range.location);
        if (!Number.isFinite(nlPos) || nlPos >= totalLen || nlPos < 0) {
          _scanned = totalLen;
          break;
        }
        _scanned = 0;
        // Normally there is exactly one in-flight request. Decode the complete
        // buffer in place, keeping the copy only for a pipelined partial line.
        const lineData = nlPos + 1 === totalLen ? _inputBuffer :
          _inputBuffer.subdataWithRange($.NSMakeRange(0, nlPos));
        const nsLine = $.NSString.alloc.initWithDataEncoding(lineData, $.NSUTF8StringEncoding);
        _inputBuffer.replaceBytesInRangeWithBytesLength($.NSMakeRange(0, nlPos + 1), null, 0);
        if (!nsLine || nsLine.isNil()) { continue; }
        const rawLine = ObjC.unwrap(nsLine).trim();
        if (!rawLine) { continue; }
        let requestID;
        try {
          const req = JSON.parse(rawLine);
          requestID = req.requestID;
          const handler = _handlers[req.op];
          if (!handler) {
            throw new Error('Unknown JXA worker operation: ' + String(req.op));
          }
          const data = handler(req.payload || {});
          _writeResponse({ requestID: requestID, ok: true, data: data });
        } catch (err) {
          const msg = String(err && err.message ? err.message : err);
          const code = (err && typeof err.errorNumber === 'number') ? (' (' + err.errorNumber + ')') : '';
          _writeResponse({ requestID: requestID, ok: false, error: msg + code });
        }
      }
    }
    """
}
