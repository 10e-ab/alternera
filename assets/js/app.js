// If you want to use Phoenix channels, run `mix help phx.gen.channel`
// to get started and then uncomment the line below.
// import "./user_socket.js"
// You can include dependencies in two ways.
//
// The simplest option is to put them in assets/vendor and
// import them using relative paths:
//
//     import "../vendor/some-package.js"
//
// Alternatively, you can `npm install some-package --prefix assets` and import
// them using a path starting with the package name:
//
//     import "some-package"
//
// If you have dependencies that try to import CSS, esbuild will generate a separate `app.css` file.
// To load it, simply add a second `<link>` to your `root.html.heex` file.
// Include phoenix_html to handle method=PUT/DELETE in forms and buttons.
import "phoenix_html";
// Establish Phoenix Socket and LiveView configuration.
import { Socket } from "phoenix";
import { LiveSocket } from "phoenix_live_view";
import { hooks as colocatedHooks } from "phoenix-colocated/alternera";
// The plugin packages' colocated hooks (generated: `mix alternera.plugin_assets`).
import { pluginHooks } from "./plugin_hooks";
import { rowLabel } from "./row_label";
import TimelineChart from "./hooks/timeline_chart";
import PageSections from "./hooks/page_sections";
import UnsavedGuard, { allowLiveReload } from "./hooks/unsaved_guard";
import LeaveGuard from "./hooks/leave_guard";
import FitPeriodLabel from "./hooks/fit_period_label";
import ReplayLayout from "./hooks/replay_layout";
import ReplaySend from "./hooks/replay_send";
import { InlineEdit, SavedMark, PictureExport, PictureSetting } from "./hooks/record_page";
import { ProseEdit } from "./hooks/prose_edit";
import { NextStepBar } from "./hooks/next_step_bar";
import ResetPicker from "./hooks/reset_picker";
import AccessPicker from "./hooks/access_picker";
import FileDragHint from "./hooks/file_drag_hint";
import ResizableTable from "./hooks/resizable_table";
import LayoutTable from "./hooks/layout_table";
import ObservatoryChart from "./hooks/observatory_chart";
import { commandPaletteData, paletteButtonData, CommandPaletteHook } from "./hooks/command_palette";
import { tenantSwitcherData, TenantSwitcherHook } from "./hooks/tenant_switcher";
import AdvancedSearchTab from "./hooks/advanced_search_tab";
import TreeRecursiveToggle from "./hooks/tree_recursive_toggle";
import CollapseLabel, { CollapseLabelContainer } from "./hooks/collapse_label";
import ActionsDropdown from "./hooks/actions_dropdown";
import AppSidebar from "./hooks/app_sidebar";
import MermaidDiagram from "./hooks/mermaid_diagram";
import LuaEditor from "./hooks/lua_editor";
import ApiDocs from "./hooks/api_docs";
import EditorFind from "./hooks/editor_find";
import YamlText from "./hooks/yaml_text";
import LayoutAddress from "./hooks/layout_address";
import TouchedFields from "./hooks/touched_fields";
import TimeAddress from "./hooks/time_address";
import EditorColumns from "./hooks/editor_columns";
import EditingFocus from "./hooks/editing_focus";
import RememberCollapse from "./hooks/remember_collapse";
import ChangesView from "./hooks/changes_view";
import PipelineFolds from "./hooks/pipeline_folds";
import FlowCanvas from "./hooks/flow_canvas";
import FlowBoxClamp from "./hooks/flow_box_clamp";
import TemplateValues from "./hooks/template_values";
import ListChangeMarks from "./hooks/list_change_marks";
import DocsHash from "./hooks/docs_hash";
import AssistantTranscript from "./hooks/assistant_transcript";
import AssistantInput from "./hooks/assistant_input";
import AssistantPlace from "./hooks/assistant_place";
import { initAssistantPlace } from "./assistant_place";
import { initAskAssistant } from "./ask_assistant";
import { initPlaceHighlight } from "./assistant_place_highlight";
import StepsScrollAnchor from "./hooks/steps_scroll_anchor";
import { SortableSteps, SortableGroupBy, SortableColumns, SortableConditions, SortableNodes } from "./hooks/sortable";
import { ConnectionTimer, PendingTimer } from "./hooks/elapsed_timer";
import { initKeyboardShortcuts, addTabShortcutHints } from "./hooks/keyboard_shortcuts";
import { initLiveLinkUrls } from "./hooks/live_link_urls";
import Workbench, { WorkbenchSplit } from "./hooks/workbench";
import { reindentJson } from "./json_reindent";
import { keepTyped } from "./keep_typed";

// A ResizeObserver whose callback changes layout makes the browser skip the rest
// of that frame's notifications and report them as an uncaught "ResizeObserver
// loop completed with undelivered notifications" error. The skipped
// notifications are re-delivered on the next frame, so nothing is lost and the
// message carries no stack to act on. Our own observers defer their layout work
// by a frame so they cannot raise it (see OverflowTabs), but observers we do not
// own — charting libraries, dev tooling, browser extensions — still can, and
// left alone the notice shows up as a page error next to real ones.
window.addEventListener("error", (event) => {
  const benign =
    event.message === "ResizeObserver loop completed with undelivered notifications." ||
    event.message === "ResizeObserver loop limit exceeded";

  if (benign) {
    event.stopImmediatePropagation();
    event.preventDefault();
    console.debug("Ignored benign ResizeObserver notice:", event.message);
  }
});

// Platform detection — used by command palette shortcut hints.
// userAgentData is the modern API (Chromium 90+); navigator.platform is the deprecated
// fallback for Firefox/Safari. Both return "MacIntel" on Apple Silicon, so the broad
// .includes("MAC") check is intentional.
window.Alternera = window.Alternera || {};
window.Alternera.isMac = (navigator.userAgentData?.platform || navigator.platform).toUpperCase().includes("MAC");

// Register commandPalette as an Alpine component via the alpine:init event,
// which Alpine fires before starting — immune to loading-order changes.
document.addEventListener("alpine:init", () => {
  window.Alpine.data("commandPalette", commandPaletteData);
  window.Alpine.data("tenantSwitcher", tenantSwitcherData);
  window.Alpine.data("paletteButton", paletteButtonData);
});

// Download hook to handle file downloads from LiveView
const DownloadHook = {
  mounted() {
    this.handleEvent("download", (payload) => {
      // Every Download hook on the page hears every "download" (LiveView
      // dispatches it on the window, with one payload object for all the
      // listeners): the page's own and the Workbench's (an API
      // definition's Download) may both be mounted, and the first saves the
      // file.
      if (payload.__downloaded) return;
      payload.__downloaded = true;
      const { content, filename, content_type } = payload;
      // Decode the base64 content
      const binaryString = atob(content);
      const bytes = new Uint8Array(binaryString.length);
      
      for (let i = 0; i < binaryString.length; i++) {
        bytes[i] = binaryString.charCodeAt(i);
      }
      
      // Create blob and download
      const blob = new Blob([bytes], { type: content_type });
      const url = window.URL.createObjectURL(blob);
      
      // Create temporary download link
      const a = document.createElement('a');
      a.href = url;
      a.download = filename;
      a.style.display = 'none';
      
      // Trigger download
      document.body.appendChild(a);
      a.click();
      
      // Cleanup
      document.body.removeChild(a);
      window.URL.revokeObjectURL(url);
    });
  }
};

// Alpine.js — the CSP build (@alpinejs/csp), vendored: it evaluates directive
// expressions without eval, so the CSP needs no 'unsafe-eval'. It accepts a
// dotted path only; put anything more in the component (hooks/*.js).
import "../vendor/alpine.min.js";
import topbar from "../vendor/topbar";
import MishkaComponents from "../vendor/mishka_components.js";

/**
 * Escapes HTML special characters to prevent XSS attacks.
 * Use this function when inserting user-controlled content into innerHTML.
 */
function escapeHtml(text) {
  if (!text || typeof text !== 'string') {
    return text || '';
  }
  const div = document.createElement('div');
  div.textContent = text;
  return div.innerHTML;
}

/**
 * Colorizes JSON content with syntax highlighting using HTML spans.
 * This function applies CSS classes for different JSON elements:
 * - .json-key: property names
 * - .json-string: string values
 * - .json-number: numeric values
 * - .json-boolean: true/false
 * - .json-null: null values
 * - .json-bracket: {}, []
 */
function colorizeJSON(jsonString) {
  if (!jsonString || typeof jsonString !== 'string') {
    return jsonString || '';
  }

  // Build result as we process character by character
  let result = '';
  let i = 0;
  const len = jsonString.length;

  while (i < len) {
    const char = jsonString[i];

    // Handle strings (quoted content)
    if (char === '"') {
      let stringContent = '"';
      i++;

      // Collect the string content, handling escaped quotes
      while (i < len) {
        const c = jsonString[i];
        stringContent += c;

        if (c === '\\' && i + 1 < len) {
          // Skip escaped character
          i++;
          stringContent += jsonString[i];
        } else if (c === '"') {
          // End of string
          i++;
          break;
        }
        i++;
      }

      // Check if this string is a property name (followed by colon)
      let j = i;
      while (j < len && /\s/.test(jsonString[j])) j++;

      const isKey = j < len && jsonString[j] === ':';
      const escapedString = stringContent
        .replace(/&/g, '&amp;')
        .replace(/</g, '&lt;')
        .replace(/>/g, '&gt;');

      if (isKey) {
        result += '<span class="json-key">' + escapedString + '</span>';
      } else {
        result += '<span class="json-string">' + escapedString + '</span>';
      }
      continue;
    }

    // Handle numbers
    if (/\d/.test(char) || (char === '-' && i + 1 < len && /\d/.test(jsonString[i + 1]))) {
      let numStr = '';
      while (i < len && /[\d.eE+\-]/.test(jsonString[i])) {
        numStr += jsonString[i];
        i++;
      }
      result += '<span class="json-number">' + numStr + '</span>';
      continue;
    }

    // Handle booleans and null
    if (char === 't' && jsonString.substr(i, 4) === 'true') {
      result += '<span class="json-boolean">true</span>';
      i += 4;
      continue;
    }
    if (char === 'f' && jsonString.substr(i, 5) === 'false') {
      result += '<span class="json-boolean">false</span>';
      i += 5;
      continue;
    }
    if (char === 'n' && jsonString.substr(i, 4) === 'null') {
      result += '<span class="json-null">null</span>';
      i += 4;
      continue;
    }

    // Handle brackets and braces
    if (char === '{' || char === '}' || char === '[' || char === ']') {
      result += '<span class="json-bracket">' + char + '</span>';
      i++;
      continue;
    }

    // Handle other characters (whitespace, commas, colons, etc.)
    if (char === '<') {
      result += '&lt;';
    } else if (char === '>') {
      result += '&gt;';
    } else if (char === '&') {
      result += '&amp;';
    } else {
      result += char;
    }
    i++;
  }

  return result;
}

/**
 * Colorizes XML content with syntax highlighting using HTML spans.
 * This function applies CSS classes for different XML elements:
 * - .xml-tag: element tags (<tag>, </tag>)
 * - .xml-tag-name: tag names
 * - .xml-attr-name: attribute names
 * - .xml-attr-value: attribute values
 * - .xml-text: text content
 * - .xml-comment: XML comments
 * - .xml-declaration: XML declaration (<?xml ?>)
 */
function colorizeXML(xmlString) {
  if (!xmlString || typeof xmlString !== 'string') {
    return xmlString || '';
  }

  let result = '';
  let i = 0;
  const len = xmlString.length;

  while (i < len) {
    const char = xmlString[i];

    // Handle XML comments
    if (char === '<' && xmlString.substr(i, 4) === '<!--') {
      let commentEnd = xmlString.indexOf('-->', i);
      if (commentEnd === -1) commentEnd = len;
      else commentEnd += 3;

      const comment = xmlString.substring(i, commentEnd)
        .replace(/&/g, '&amp;')
        .replace(/</g, '&lt;')
        .replace(/>/g, '&gt;');
      result += '<span class="xml-comment">' + comment + '</span>';
      i = commentEnd;
      continue;
    }

    // Handle XML declaration (<?xml ?>)
    if (char === '<' && xmlString.substr(i, 2) === '<?') {
      let declEnd = xmlString.indexOf('?>', i);
      if (declEnd === -1) declEnd = len;
      else declEnd += 2;

      const declaration = xmlString.substring(i, declEnd)
        .replace(/&/g, '&amp;')
        .replace(/</g, '&lt;')
        .replace(/>/g, '&gt;');
      result += '<span class="xml-declaration">' + declaration + '</span>';
      i = declEnd;
      continue;
    }

    // Handle XML tags
    if (char === '<') {
      let tagEnd = i;
      let inQuote = false;
      let quoteChar = null;

      // Find end of tag, respecting quoted attributes
      while (tagEnd < len) {
        const c = xmlString[tagEnd];
        if ((c === '"' || c === "'") && (tagEnd === i + 1 || xmlString[tagEnd - 1] !== '\\')) {
          if (!inQuote) {
            inQuote = true;
            quoteChar = c;
          } else if (c === quoteChar) {
            inQuote = false;
            quoteChar = null;
          }
        }
        if (c === '>' && !inQuote) {
          tagEnd++;
          break;
        }
        tagEnd++;
      }

      const tagContent = xmlString.substring(i, tagEnd);
      result += colorizeXMLTag(tagContent);
      i = tagEnd;
      continue;
    }

    // Handle text content
    if (char !== '<') {
      let textEnd = i;
      while (textEnd < len && xmlString[textEnd] !== '<') {
        textEnd++;
      }
      const text = xmlString.substring(i, textEnd).trim();
      if (text) {
        const escapedText = text
          .replace(/&/g, '&amp;')
          .replace(/</g, '&lt;')
          .replace(/>/g, '&gt;');
        result += '<span class="xml-text">' + escapedText + '</span>';
      } else {
        // Preserve whitespace
        result += xmlString.substring(i, textEnd);
      }
      i = textEnd;
      continue;
    }

    i++;
  }

  return result;
}

/**
 * Helper function to colorize individual XML tags
 */
function colorizeXMLTag(tagString) {
  // Escape HTML entities first
  let result = '<span class="xml-tag">&lt;';
  let i = 1; // Skip opening <
  const len = tagString.length - 1; // Skip closing >

  // Handle closing tags
  if (tagString[1] === '/') {
    result += '/';
    i++;
  }

  // Extract tag name
  let tagName = '';
  while (i < len && !/[\s/>]/.test(tagString[i])) {
    tagName += tagString[i];
    i++;
  }

  result += '<span class="xml-tag-name">' + escapeHtml(tagName) + '</span>';

  // Handle self-closing check and attributes
  let inAttrValue = false;
  let quoteChar = null;

  while (i < len) {
    const char = tagString[i];

    if (char === '"' || char === "'") {
      if (!inAttrValue) {
        inAttrValue = true;
        quoteChar = char;
        result += char;
      } else if (char === quoteChar) {
        inAttrValue = false;
        quoteChar = null;
        result += '</span>' + char;
      } else {
        result += char;
      }
      i++;
      continue;
    }

    if (inAttrValue) {
      // Inside attribute value
      if (char === '<') result += '&lt;';
      else if (char === '>') result += '&gt;';
      else if (char === '&') result += '&amp;';
      else result += char;
      i++;
      continue;
    }

    // Handle attribute names
    if (/[a-zA-Z_:]/.test(char)) {
      let attrName = '';
      while (i < len && /[a-zA-Z0-9_:\-.]/.test(tagString[i])) {
        attrName += tagString[i];
        i++;
      }
      result += '<span class="xml-attr-name">' + escapeHtml(attrName) + '</span>';
      continue;
    }

    // Handle equals sign
    if (char === '=') {
      result += char;
      i++;
      // Skip whitespace before quote
      while (i < len && /\s/.test(tagString[i])) {
        result += tagString[i];
        i++;
      }
      // Start attribute value span
      if (i < len && (tagString[i] === '"' || tagString[i] === "'")) {
        result += '<span class="xml-attr-value">';
      }
      continue;
    }

    // Handle self-closing slash
    if (char === '/' && i + 1 < len && tagString[i + 1] === '>') {
      result += '/';
      i++;
      continue;
    }

    // Any other character of the tag is recorded traffic: escaped, so a
    // stray "<" cannot open markup of its own in the body pane.
    result += char === '<' ? '&lt;' : char === '>' ? '&gt;' : char === '&' ? '&amp;' : char;
    i++;
  }

  result += '&gt;</span>';
  return result;
}

/**
 * Colorizes HTML content with syntax highlighting using HTML spans.
 * This function applies CSS classes for different HTML elements:
 * - .html-tag: element tags (<tag>, </tag>)
 * - .html-tag-name: tag names
 * - .html-attr-name: attribute names
 * - .html-attr-value: attribute values
 * - .html-text: text content
 * - .html-comment: HTML comments
 * - .html-doctype: DOCTYPE declaration
 */
function colorizeHTML(htmlString) {
  if (!htmlString || typeof htmlString !== 'string') {
    return htmlString || '';
  }

  let result = '';
  let i = 0;
  const len = htmlString.length;

  while (i < len) {
    const char = htmlString[i];

    // Handle HTML comments
    if (char === '<' && htmlString.substr(i, 4) === '<!--') {
      let commentEnd = htmlString.indexOf('-->', i);
      if (commentEnd === -1) commentEnd = len;
      else commentEnd += 3;

      const comment = htmlString.substring(i, commentEnd)
        .replace(/&/g, '&amp;')
        .replace(/</g, '&lt;')
        .replace(/>/g, '&gt;');
      result += '<span class="html-comment">' + comment + '</span>';
      i = commentEnd;
      continue;
    }

    // Handle DOCTYPE declaration
    if (char === '<' && htmlString.substr(i, 9).toLowerCase() === '<!doctype') {
      let doctypeEnd = htmlString.indexOf('>', i);
      if (doctypeEnd === -1) doctypeEnd = len;
      else doctypeEnd += 1;

      const doctype = htmlString.substring(i, doctypeEnd)
        .replace(/&/g, '&amp;')
        .replace(/</g, '&lt;')
        .replace(/>/g, '&gt;');
      result += '<span class="html-doctype">' + doctype + '</span>';
      i = doctypeEnd;
      continue;
    }

    // Handle HTML tags
    if (char === '<') {
      let tagEnd = i;
      let inQuote = false;
      let quoteChar = null;

      // Find end of tag, respecting quoted attributes
      while (tagEnd < len) {
        const c = htmlString[tagEnd];
        if ((c === '"' || c === "'") && (tagEnd === i + 1 || htmlString[tagEnd - 1] !== '\\')) {
          if (!inQuote) {
            inQuote = true;
            quoteChar = c;
          } else if (c === quoteChar) {
            inQuote = false;
            quoteChar = null;
          }
        }
        if (c === '>' && !inQuote) {
          tagEnd++;
          break;
        }
        tagEnd++;
      }

      const tagContent = htmlString.substring(i, tagEnd);
      result += colorizeHTMLTag(tagContent);
      i = tagEnd;
      continue;
    }

    // Handle text content
    if (char !== '<') {
      let textEnd = i;
      while (textEnd < len && htmlString[textEnd] !== '<') {
        textEnd++;
      }
      const text = htmlString.substring(i, textEnd).trim();
      if (text) {
        const escapedText = text
          .replace(/&/g, '&amp;')
          .replace(/</g, '&lt;')
          .replace(/>/g, '&gt;');
        result += '<span class="html-text">' + escapedText + '</span>';
      } else {
        // Preserve whitespace
        result += htmlString.substring(i, textEnd);
      }
      i = textEnd;
      continue;
    }

    i++;
  }

  return result;
}

/**
 * Helper function to colorize individual HTML tags
 */
function colorizeHTMLTag(tagString) {
  // Escape HTML entities first
  let result = '<span class="html-tag">&lt;';
  let i = 1; // Skip opening <
  const len = tagString.length - 1; // Skip closing >

  // Handle closing tags
  if (tagString[1] === '/') {
    result += '/';
    i++;
  }

  // Extract tag name
  let tagName = '';
  while (i < len && !/[\s/>]/.test(tagString[i])) {
    tagName += tagString[i];
    i++;
  }

  result += '<span class="html-tag-name">' + escapeHtml(tagName) + '</span>';

  // Handle self-closing check and attributes
  let inAttrValue = false;
  let quoteChar = null;

  while (i < len) {
    const char = tagString[i];

    if (char === '"' || char === "'") {
      if (!inAttrValue) {
        inAttrValue = true;
        quoteChar = char;
        result += char;
      } else if (char === quoteChar) {
        inAttrValue = false;
        quoteChar = null;
        result += '</span>' + char;
      } else {
        result += char;
      }
      i++;
      continue;
    }

    if (inAttrValue) {
      // Inside attribute value
      if (char === '<') result += '&lt;';
      else if (char === '>') result += '&gt;';
      else if (char === '&') result += '&amp;';
      else result += char;
      i++;
      continue;
    }

    // Handle attribute names
    if (/[a-zA-Z_:\-]/.test(char)) {
      let attrName = '';
      while (i < len && /[a-zA-Z0-9_:\-.]/.test(tagString[i])) {
        attrName += tagString[i];
        i++;
      }
      result += '<span class="html-attr-name">' + escapeHtml(attrName) + '</span>';
      continue;
    }

    // Handle equals sign
    if (char === '=') {
      result += char;
      i++;
      // Skip whitespace before quote
      while (i < len && /\s/.test(tagString[i])) {
        result += tagString[i];
        i++;
      }
      // Start attribute value span
      if (i < len && (tagString[i] === '"' || tagString[i] === "'")) {
        result += '<span class="html-attr-value">';
      }
      continue;
    }

    // Handle self-closing slash
    if (char === '/' && i + 1 < len && tagString[i + 1] === '>') {
      result += '/';
      i++;
      continue;
    }

    // Any other character of the tag is recorded traffic: escaped, so a
    // stray "<" cannot open markup of its own in the body pane.
    result += char === '<' ? '&lt;' : char === '>' ? '&gt;' : char === '&' ? '&amp;' : char;
    i++;
  }

  result += '&gt;</span>';
  return result;
}

// Hook to handle body display and prettification
const BodyDisplay = {
  // Colorize `text` with the highlighter for this body's content type.
  // Returns null when the body is not JSON/XML/HTML, so callers can fall back
  // to plain text.
  colorizeFor(text) {
    if (this.isJSON) return colorizeJSON(text);
    if (this.isXML) return colorizeXML(text);
    if (this.isHTML) return colorizeHTML(text);
    return null;
  },

  mounted() {
    // Alpine watches the whole document and, for every node a batch of
    // changes removed, asks every node the batch added whether it holds it:
    // removed × added. Colouring writes one span per token, and a patch
    // that puts the plain text back takes them all out again, so a long
    // assistant transcript (a thousand tool cards, 46 000 spans) froze the
    // page for half a minute on one sidebar update. The spans carry no
    // Alpine directive: Alpine skips changes inside an element marked so.
    this.el._x_ignoreMutationObserver = true;

    // Check if content is already prettified from server-side render
    const isPrettifiedAttr = this.el.dataset.isPrettified;
    this.isPrettified = isPrettifiedAttr === 'true';

    // Check if this is JSON content
    const isJSONAttr = this.el.dataset.isJson;
    this.isJSON = isJSONAttr === 'true';

    // Check if this is XML content
    const isXMLAttr = this.el.dataset.isXml;
    this.isXML = isXMLAttr === 'true';

    // Check if this is HTML content
    const isHTMLAttr = this.el.dataset.isHtml;
    this.isHTML = isHTMLAttr === 'true';

    // A body inside a closed <details> (an assistant tool card's Input and
    // Result) is coloured when the details first opens: a long transcript
    // holds a thousand of them, and colouring them all on mount added tens
    // of thousands of spans nobody saw, which every later patch of the
    // sidebar then had to walk.
    //
    // The raw body is NOT shipped alongside the prettified one — doing that
    // doubled the wire cost of every expanded row (a 75 KB body cost 150 KB).
    // "Raw" asks the server for it (show_raw_body answers with `content`);
    // `originalContent` is only the fallback for when that round-trip fails.
    this.originalContent = this.el.textContent;
    this.prettifiedContent = null;
    this.paint = () => {
      this.painted = true;
      const colorized = this.colorizeFor(this.el.textContent);
      if (colorized !== null) {
        this.el.innerHTML = colorized;
        if (this.isPrettified) this.prettifiedContent = colorized;
      } else if (this.isPrettified) {
        this.prettifiedContent = this.el.innerHTML;
      }
    };
    this.closedDetails = this.el.closest("details:not([open])");
    if (this.closedDetails) {
      this.painted = false;
      this.onDetailsToggle = () => {
        if (!this.closedDetails.open || this.painted) return;
        this.paint();
        this.originalTextContent = this.el.textContent;
      };
      this.closedDetails.addEventListener("toggle", this.onDetailsToggle);
    } else {
      this.paint();
    }

    this.originalTextContent = this.el.textContent;
    this.isExpanded = false;

    // Check if there's nested JSON from data attribute
    const hasNestedAttr = this.el.dataset.hasNested;
    this.hasNested = hasNestedAttr === 'true';

    // Store the phx-target from the data attribute for button updates
    this.phxTarget = this.el.dataset.target;

    this.handleEvent("update_body_display", (payload) => {
      
      if (payload.body_id === this.el.id) {
        
        const container = this.el.parentElement;
        
        if (payload.swap_content) {
          // The body itself changed under the pane (a peek at a body with
          // masked parts, or hiding it again): `content` is the body as it
          // is now and `prettified` its formatted form, when it has one. The
          // pane keeps the view it is in, Raw or formatted.
          this.originalContent = payload.content;

          const formatted =
            this.isPrettified && typeof payload.prettified === "string"
              ? payload.prettified
              : null;

          this.el.textContent = formatted !== null ? formatted : payload.content;

          const colorized = this.colorizeFor(this.el.textContent);
          if (colorized !== null) this.el.innerHTML = colorized;

          this.originalTextContent = this.el.textContent;
          if (this.isPrettified) this.prettifiedContent = this.el.innerHTML;

          // The expanded nested form was made of the other body; the pane
          // goes back to the formatted one, and its button with it.
          if (this.isExpanded) {
            this.isExpanded = false;
            const expandBtn = container.querySelector('button[phx-click="collapse_nested_json"]');
            if (expandBtn) {
              expandBtn.innerHTML = '';
              const iconSpan = document.createElement('span');
              iconSpan.innerHTML = '<svg class="w-3 h-3 mr-1" fill="none" stroke="currentColor" viewBox="0 0 24 24"><path stroke-linecap="round" stroke-linejoin="round" stroke-width="2" d="M4 8V4m0 0h4M4 4l5 5m11-1V4m0 0h-4m4 0l-5 5M4 16v4m0 0h4m-4 0l5-5m11 5l-5-5m5 5v-4m0 4h-4"></path></svg>';
              expandBtn.appendChild(iconSpan.firstChild);
              expandBtn.appendChild(document.createTextNode(' Prettify nested'));
              expandBtn.setAttribute('phx-click', 'expand_nested_json');
              expandBtn.setAttribute('title', 'Prettify nested JSON strings');
              if (this.phxTarget) expandBtn.setAttribute('phx-target', this.phxTarget);
            }
          }
        } else if (payload.is_expanded) {
          // Handle expanded nested JSON
          if (!this.isPrettified) {
            this.originalContent = this.el.textContent;
            this.originalTextContent = this.el.textContent;
          }
          // Apply syntax highlighting to expanded JSON
          const colorized = colorizeJSON(payload.content);
          this.el.innerHTML = colorized;
          this.isPrettified = true;
          this.isExpanded = true;
          
          // Update expand button to show "Raw nested"
          const expandBtn = container.querySelector('button[phx-click="expand_nested_json"]');
          if (expandBtn) {
            const icon = expandBtn.querySelector('svg');
            expandBtn.innerHTML = '';
            const newIcon = document.createElement('span');
            newIcon.innerHTML = '<svg class="w-3 h-3 mr-1" fill="none" stroke="currentColor" viewBox="0 0 24 24"><path stroke-linecap="round" stroke-linejoin="round" stroke-width="2" d="M9 19l-7-7 7-7m8 14l7-7-7-7"></path></svg>';
            expandBtn.appendChild(newIcon.firstChild);
            expandBtn.appendChild(document.createTextNode(' Raw nested'));
            expandBtn.setAttribute('phx-click', 'collapse_nested_json');
            expandBtn.setAttribute('title', 'Show raw nested view');
            if (this.phxTarget) expandBtn.setAttribute('phx-target', this.phxTarget);
          }
          
          // Keep the Original button visible (don't hide it)
          
        } else if (payload.is_collapsed) {
          // Handle collapse back to prettified state
          if (this.prettifiedContent) {
            this.el.innerHTML = this.prettifiedContent;
            this.isPrettified = true;
            this.isExpanded = false;
            
            // Reset expand button back to "Prettify nested"
            const expandBtn = container.querySelector('button[phx-click="collapse_nested_json"]');
            if (expandBtn) {
              expandBtn.innerHTML = '';
              const iconHtml = '<svg class="w-3 h-3 mr-1" fill="none" stroke="currentColor" viewBox="0 0 24 24"><path stroke-linecap="round" stroke-linejoin="round" stroke-width="2" d="M4 8V4m0 0h4M4 4l5 5m11-1V4m0 0h-4m4 0l-5 5M4 16v4m0 0h4m-4 0l5-5m11 5l-5-5m5 5v-4m0 4h-4"></path></svg>';
              const iconSpan = document.createElement('span');
              iconSpan.innerHTML = iconHtml;
              expandBtn.appendChild(iconSpan.firstChild);
              expandBtn.appendChild(document.createTextNode(' Prettify nested'));
              expandBtn.setAttribute('phx-click', 'expand_nested_json');
              expandBtn.setAttribute('title', 'Prettify nested JSON strings');
              if (this.phxTarget) expandBtn.setAttribute('phx-target', this.phxTarget);
            }
          }
          
        } else if (payload.is_prettified && !this.isExpanded) {
          // Handle regular prettification

          if (payload.content) {
            // Server sent new prettified content
            if (!this.isPrettified) {
              this.originalContent = this.el.textContent;
              this.originalTextContent = this.el.textContent;
            }

            // Apply syntax highlighting for this body's content type
            const colorized = this.colorizeFor(payload.content);
            if (colorized !== null) {
              this.el.innerHTML = colorized;
              this.prettifiedContent = colorized;
            } else {
              this.el.textContent = payload.content;
              this.prettifiedContent = this.el.innerHTML;
            }
          } else if (this.prettifiedContent) {
            // Server just sent toggle command, restore from stored prettified content
            this.el.innerHTML = this.prettifiedContent;
          } else {
            // Nothing prettified to restore (the server could not reformat this
            // body). Keep the text as-is but put the colors back — dropping them
            // is what makes a Raw/Prettify round trip come back monochrome.
            const colorized = this.colorizeFor(this.el.textContent);
            if (colorized !== null) this.el.innerHTML = colorized;
          }
          
          this.isPrettified = true;
          this.isExpanded = false;
          
          
          // Update prettify button to show "Original"
          const button = container.querySelector('button[phx-click="prettify_body"]');
          if (button) {
            const icon = button.querySelector('svg');
            const bodyId = button.getAttribute('phx-value-body-id');

            button.innerHTML = '';
            if (icon) button.appendChild(icon.cloneNode(true));
            button.appendChild(document.createTextNode(' Raw'));
            button.setAttribute('phx-click', 'show_raw_body');
            button.setAttribute('phx-value-body-id', bodyId);
            button.setAttribute('title', 'Show raw format');
            if (this.phxTarget) button.setAttribute('phx-target', this.phxTarget);
          }
          
          // Show expand button if there's nested JSON (check from payload or stored state)
          if (payload.has_nested === true) {
            // Server confirmed there's nested JSON
            this.hasNested = true;
            const expandBtn = document.getElementById(`expand-button-${payload.body_id}`);
            if (expandBtn) {
              expandBtn.style.display = '';
            }
          } else if (this.hasNested) {
            // We know from before that there's nested JSON, show the button
            const expandBtn = document.getElementById(`expand-button-${payload.body_id}`);
            if (expandBtn) {
              expandBtn.style.display = '';
            }
          }
          // Only update stored state to false if server explicitly checked and found no nested
          // Don't update if payload.has_nested is undefined or the check failed
          
        } else if (payload.is_prettified === false) {
          // Show original content (RAW) - explicit check for false

          // The server sends the raw body with the event rather than the page
          // shipping a second copy of every body up front. Fall back to the
          // cached text only if the handler answered without content.
          const raw =
            payload.content !== undefined && payload.content !== null
              ? payload.content
              : this.originalContent;

          if (raw) {
            this.originalContent = raw;
            this.el.textContent = raw;

            // Raw means unformatted, not uncolored: mounted() colorizes raw
            // bodies too, so re-apply the highlighting here as well.
            const colorized = this.colorizeFor(this.el.textContent);
            if (colorized !== null) this.el.innerHTML = colorized;
          }

          this.isPrettified = false;
          this.isExpanded = false;
          
          
          // Hide expand button when going back to original
          const expandBtn = container.querySelector('[id^="expand-button-"]');
          if (expandBtn) {
            expandBtn.style.display = 'none';
          }
          
          // Reset buttons to original state
          const allButtons = container.querySelectorAll('button');
          
          allButtons.forEach(btn => {
            const clickHandler = btn.getAttribute('phx-click') || '';
            
            // Only reset the prettify/raw button (not expand/collapse)
            if (clickHandler === 'show_raw_body' || clickHandler === 'prettify_body') {
              const bodyId = btn.getAttribute('phx-value-body-id') || this.el.id.replace('body-', '');
              const recordId = btn.getAttribute('phx-value-record-id') || this.el.dataset.recordId;
              const recordType = btn.getAttribute('phx-value-record-type') || this.el.dataset.recordType;

              btn.innerHTML = '';
              const iconHtml = '<svg class="w-3 h-3 mr-1" fill="none" stroke="currentColor" viewBox="0 0 24 24"><path stroke-linecap="round" stroke-linejoin="round" stroke-width="2" d="M10 20l2-2m0 0l2-2m-2 2l-2-2m2 2l2 2m7-2a9 9 0 11-18 0 9 9 0 0118 0z"></path></svg>';
              const iconSpan = document.createElement('span');
              iconSpan.innerHTML = iconHtml;
              btn.appendChild(iconSpan.firstChild);
              btn.appendChild(document.createTextNode(' Prettify'));
              btn.setAttribute('phx-click', 'prettify_body');
              btn.setAttribute('phx-value-body-id', bodyId);
              if (recordId) btn.setAttribute('phx-value-record-id', recordId);
              if (recordType) btn.setAttribute('phx-value-record-type', recordType);
              btn.setAttribute('title', 'Prettify JSON');
              if (this.phxTarget) btn.setAttribute('phx-target', this.phxTarget);
              btn.style.display = '';
            }

            // Reset expand/collapse button back to expand
            if (clickHandler === 'collapse_nested_json') {
              const bodyId = btn.getAttribute('phx-value-body-id') || this.el.id.replace('body-', '');
              const recordId = btn.getAttribute('phx-value-record-id') || this.el.dataset.recordId;
              const recordType = btn.getAttribute('phx-value-record-type') || this.el.dataset.recordType;

              btn.innerHTML = '';
              const iconHtml = '<svg class="w-3 h-3 mr-1" fill="none" stroke="currentColor" viewBox="0 0 24 24"><path stroke-linecap="round" stroke-linejoin="round" stroke-width="2" d="M4 8V4m0 0h4M4 4l5 5m11-1V4m0 0h-4m4 0l-5 5M4 16v4m0 0h4m-4 0l5-5m11 5l-5-5m5 5v-4m0 4h-4"></path></svg>';
              const iconSpan = document.createElement('span');
              iconSpan.innerHTML = iconHtml;
              btn.appendChild(iconSpan.firstChild);
              btn.appendChild(document.createTextNode(' Prettify nested'));
              btn.setAttribute('phx-click', 'expand_nested_json');
              btn.setAttribute('phx-value-body-id', bodyId);
              if (recordId) btn.setAttribute('phx-value-record-id', recordId);
              if (recordType) btn.setAttribute('phx-value-record-type', recordType);
              btn.setAttribute('title', 'Prettify nested JSON strings');
              if (this.phxTarget) btn.setAttribute('phx-target', this.phxTarget);
              // Hide it since we're back to original
              btn.style.display = 'none';
            }
          });
        }
      }
    });
  },
  
  destroyed() {
    if (this.closedDetails) this.closedDetails.removeEventListener("toggle", this.onDetailsToggle);
  },
  
  updated() {
    // Not coloured yet (a closed <details>, see mounted): it is when it opens.
    if (this.closedDetails && !this.painted && !this.closedDetails.open) return;
    this.painted = true;

    // Check if prettified state changed in data attribute
    const isPrettifiedAttr = this.el.dataset.isPrettified;
    const isJSONAttr = this.el.dataset.isJson;
    const isXMLAttr = this.el.dataset.isXml;
    const isHTMLAttr = this.el.dataset.isHtml;

    this.isPrettified = isPrettifiedAttr === 'true';
    this.isJSON = isJSONAttr === 'true';
    this.isXML = isXMLAttr === 'true';
    this.isHTML = isHTMLAttr === 'true';

    // Check if content needs colorization
    // If it's prettified JSON/XML/HTML but doesn't have our color spans, we need to colorize
    if (this.isPrettified && (this.isJSON || this.isXML || this.isHTML)) {
      const hasColorSpans = this.el.innerHTML.includes('class="json-') || this.el.innerHTML.includes('class="xml-') || this.el.innerHTML.includes('class="html-');
      const currentTextContent = this.el.textContent;
      const contentChanged = this.originalTextContent !== currentTextContent;

      // Apply colorization if we don't have color spans OR if content changed
      if (!hasColorSpans || contentChanged) {
        this.originalTextContent = currentTextContent;

        if (this.isJSON) {
          const colorized = colorizeJSON(this.el.textContent);
          this.el.innerHTML = colorized;
          this.prettifiedContent = colorized;
        } else if (this.isXML) {
          const colorized = colorizeXML(this.el.textContent);
          this.el.innerHTML = colorized;
          this.prettifiedContent = colorized;
        } else if (this.isHTML) {
          const colorized = colorizeHTML(this.el.textContent);
          this.el.innerHTML = colorized;
          this.prettifiedContent = colorized;
        }
      }
    } else if (this.isJSON || this.isXML || this.isHTML) {
      // Content the server could not prettify (a cut JSON document, say) is
      // still coloured on mount; a re-render of the template around it
      // patches the plain text back in, so colour it again here.
      const hasColorSpans = this.el.querySelector('span[class^="json-"], span[class^="xml-"], span[class^="html-"]') !== null;
      if (!hasColorSpans) {
        const colorized = this.colorizeFor(this.el.textContent);
        if (colorized !== null) this.el.innerHTML = colorized;
        this.originalTextContent = this.el.textContent;
      }
    }
  }
};

// The chevron slot is an expandable row's keyboard-reachable button.
const setRowAriaExpanded = (mainRowContent, expanded) => {
  const toggle = mainRowContent.querySelector(":scope > .expand-chevron-slot");
  if (toggle) toggle.setAttribute("aria-expanded", expanded ? "true" : "false");
};

// The chevron button is named after its row as it takes focus, so a screen
// reader tabbing down a table hears which row each one opens. Naming it in
// the markup would put the label in every streamed row's diff a second time;
// the static "Details" inside it stands until then.
const nameRowToggleOnFocus = (container) => {
  container.addEventListener("focusin", (e) => {
    const toggle = e.target.closest(".expand-chevron-slot");
    if (!toggle || toggle.hasAttribute("aria-label")) return;
    const label = rowLabel(toggle.closest(".main-row-content"));
    if (label) toggle.setAttribute("aria-label", `Details: ${label}`);
  });
};

// Hook to handle row expansion in the monitoring view
// Works with both table-based (tr) and div-based row structures
// The client-side half of server-controlled row expansion, delegated from the
// rows container. The server round-trip itself is a plain phx-click on the row.
//
// Both halves used to live in a per-row phx-click that serialised JS.dispatch +
// JS.toggle_class + JS.push — spelling the row's DOM id out twice inside ~490
// bytes of HTML-escaped JSON, on every row, with the stream inserting twice per
// exchange. Only the push needs the server, so only the push stayed in markup.
const ServerRowExpander = {
  mounted() {
    nameRowToggleOnFocus(this.el);
    this.el.addEventListener("click", (e) => {
      // Same exclusions as RowExpander: opt-out elements and the details pane.
      if (e.target.closest("[data-no-expand]")) return;
      if (e.target.closest(".row-details")) return;

      const mainRowContent = e.target.closest(".main-row-content");
      if (!mainRowContent || !this.el.contains(mainRowContent)) return;

      const row = mainRowContent.closest("[data-row-id]");
      if (!row) return;

      // rp:before-toggle must fire BEFORE row-expanded flips — the window
      // listener reads the pre-toggle state to decide whether it is a collapse.
      row.dispatchEvent(new CustomEvent("rp:before-toggle", { bubbles: true }));
      const expanded = row.classList.toggle("row-expanded");
      // The server's patch sets aria-expanded too; flipping it here keeps the
      // chevron button truthful during the round trip.
      setRowAriaExpanded(mainRowContent, expanded);
    });
  }
};

const RowExpander = {
  mounted() {
    nameRowToggleOnFocus(this.el);
    // Handle click events on rows
    this.el.addEventListener("click", (e) => {
      // Ignore clicks on elements with data-no-expand attribute
      // Don't stop propagation - let phx-click events still fire
      if (e.target.closest("[data-no-expand]")) {
        return;
      }

      // Ignore clicks inside row-details - collapsing happens via the row header
      if (e.target.closest(".row-details")) {
        return;
      }

      // Check if we clicked on the main row content
      const mainRowContent = e.target.closest(".main-row-content");
      if (!mainRowContent) return;

      // Find the parent row element (works with tr or div via data-row-id)
      const row = mainRowContent.closest("[data-row-id]");
      if (!row) return;

      const rowId = row.getAttribute("data-row-id");
      if (!rowId) return;

      // Find the details div within this row
      const detailsDiv = row.querySelector(".row-details");
      if (!detailsDiv) return;

      // Toggle visibility
      if (detailsDiv.style.display === "none" || detailsDiv.style.display === "") {
        detailsDiv.style.display = "block";
        // Only row-expanded, as ServerRowExpander does. Both the expanded and
        // the hover colours live in .alternera-row / .alternera-row.row-expanded now, so
        // adding the old utilities here would put a second, higher-layer copy
        // of them on the row and make the two drift apart.
        row.classList.add("row-expanded");
        setRowAriaExpanded(mainRowContent, true);

        // Auto-prettify JSON content when expanding
        const formatButtons = detailsDiv.querySelectorAll('button[phx-click="prettify_body"]');
        formatButtons.forEach(btn => {
          // Trigger click to prettify
          btn.click();
        });

        // Notify server that we expanded a row (for auto-pause)
        this.pushEvent("client_expanded_row", {id: rowId});
      } else {
        detailsDiv.style.display = "none";
        row.classList.remove("row-expanded");
        setRowAriaExpanded(mainRowContent, false);

        // Notify server that we collapsed a row (for auto-pause)
        this.pushEvent("client_collapsed_row", {id: rowId});
      }
    });
  }
};

// The single toast container.
//
// It is a live region that exists before any toast does: a screen reader
// announces content changing *inside* a live region, so a region created in the
// same breath as its first message is not reliably announced. It is also the
// flex column the toasts stack in — they used to be individually
// `fixed top-4 right-4` and so rendered exactly on top of each other.
const ensureToastRegion = () => {
  let region = document.getElementById("toast-region");

  if (!region) {
    region = document.createElement("div");
    region.id = "toast-region";
    // pointer-events-none so the empty column never swallows clicks; each toast
    // turns them back on for itself.
    // z-[70]: over everything, modals (z-50) and the assistant sidebar
    // included, which is lifted to 60 while a dialog is open (app.css).
    region.className = "fixed top-4 right-4 z-[70] flex flex-col items-end gap-2 max-w-md pointer-events-none";
    region.setAttribute("role", "region");
    region.setAttribute("aria-label", "Notifications");
    region.setAttribute("aria-live", "polite");
    document.body.appendChild(region);
  }

  return region;
};

// The toast with this id (`showNotification`'s `id`), if one is up.
function findToast(id) {
  return Array.from(document.querySelectorAll("[data-toast-id]")).find((el) => el.dataset.toastId === id) || null;
}

function dismissToast(toast) {
  clearTimeout(toast._toastTimer);
  toast.classList.remove('translate-x-0');
  toast.classList.add('translate-x-full');
  setTimeout(() => toast.remove(), 300);
}

// Messages a `notify_*` helper toasted in the last few seconds. The helper
// pushes a toast and also puts the same text in the flash; that flash must
// not be toasted a second time, on this page or, when the same reply
// navigates, on the next one. Each entry stands for one toast and is used
// up by the one flash that repeats it, so a later message with the same
// text (a second "deleted") is still shown. Kept here, not in the hook,
// because the next page's hook is a new one.
const pushedToasts = new Map();
const PUSHED_TOAST_MS = 4000;

function notePushedToast(message) {
  const now = Date.now();
  for (const [text, entry] of pushedToasts) {
    if (now - entry.at > PUSHED_TOAST_MS) pushedToasts.delete(text);
  }
  const entry = pushedToasts.get(message);
  pushedToasts.set(message, { at: now, count: entry ? entry.count + 1 : 1 });
}

// Whether `message` repeats a pushed toast, using that toast up if so.
function takePushedToast(message) {
  const entry = pushedToasts.get(message);
  if (!entry || Date.now() - entry.at > PUSHED_TOAST_MS) return false;
  if (entry.count > 1) entry.count -= 1;
  else pushedToasts.delete(message);
  return true;
}

// Notification Hook for showing toast notifications
const NotificationHook = {
  mounted() {
    // The flash, which `flash_group` writes as data (Layouts.flash_group/1):
    // what the page arrived with (a message put with `put_flash` before a
    // redirect or a navigation: a refusal, "not found", "deleted") and what
    // a later reply puts there without navigating.
    this.shownFlash = new Set();
    const group = document.getElementById("flash-group");
    if (group) {
      this.flashObserver = new MutationObserver(() => this.scheduleFlash());
      this.flashObserver.observe(group, { childList: true });
    }
    this.showFlash();

    // `id` replaces a toast with the same id in place (one toast that
    // grows, as live-editing changes do); `persist` keeps it until it is
    // dismissed, by its ✕ or by "notification-dismiss" {id}; `action`
    // {label, selector} adds a button that scrolls to an element of the
    // page and flashes it (AlterneraWeb.EditingFeedback); `link_item` is the
    // key of the item the link opens, as `<.item_link>`'s.
    this.handleEvent("notification", (payload) => {
      if (typeof payload.message === "string") notePushedToast(payload.message);
      this.showNotification(payload.type, payload.message, payload.persist === true, payload.link, payload.link_text, payload.duration, payload.id, payload.action, payload.link_item);
    });

    this.handleEvent("notification-dismiss", ({ id }) => {
      const toast = id && findToast(id);
      if (toast) dismissToast(toast);
    });
    
    // Handle disconnection
    this.el.addEventListener("phx:disconnected", () => {
      this.showNotification("error", "Connection lost. Attempting to reconnect...");
    });
    
    // Handle reconnection
    this.el.addEventListener("phx:connected", () => {
      // Only show if we were previously disconnected
      if (this.wasDisconnected) {
        this.showNotification("success", "Connection restored");
        this.wasDisconnected = false;
      }
    });
    
    // Track disconnection state
    this.wasDisconnected = false;
    
    // Track connection state
    this.connectionErrorNotification = null;
    
    // Monitor the actual Phoenix socket state
    const checkConnection = () => {
      if (window.liveSocket && !window.liveSocket.isConnected()) {
        if (!this.wasDisconnected) {
          this.wasDisconnected = true;
          // Show persistent error notification when first disconnected
          this.connectionErrorNotification = this.showNotification(
            "error", 
            "Connection lost. Attempting to reconnect...", 
            true // persist = true
          );
        }
      } else if (this.wasDisconnected && window.liveSocket && window.liveSocket.isConnected()) {
        this.wasDisconnected = false;
        
        // Remove the persistent error notification if it exists
        if (this.connectionErrorNotification) {
          this.connectionErrorNotification.classList.remove('translate-x-0');
          this.connectionErrorNotification.classList.add('translate-x-full');
          setTimeout(() => {
            if (this.connectionErrorNotification) {
              this.connectionErrorNotification.remove();
              this.connectionErrorNotification = null;
            }
          }, 300);
        }
        
        // Show temporary success notification
        this.showNotification("success", "Connection restored", false);
      }
    };
    
    // Check connection status periodically
    this.connectionInterval = setInterval(checkConnection, 2000);
  },
  
  destroyed() {
    // Clean up interval when hook is destroyed
    if (this.connectionInterval) {
      clearInterval(this.connectionInterval);
    }
    if (this.flashObserver) this.flashObserver.disconnect();
  },
  
  // After the reply's own events: a `notify_*` toast pushed in the same
  // reply as the flash it repeats is noted before the flash is looked at.
  scheduleFlash() {
    if (this.flashPending) return;
    this.flashPending = true;
    setTimeout(() => {
      this.flashPending = false;
      this.showFlash();
    }, 0);
  },

  // Shows each flash message once, then clears the flash, so a later
  // server-side navigation from this page does not carry it on. Until the
  // clear comes back, a message already shown is not shown again.
  showFlash() {
    const items = document.querySelectorAll("#flash-group [data-flash-kind]");
    if (items.length === 0) {
      this.shownFlash.clear();
      return;
    }
    items.forEach((el) => {
      const message = el.dataset.flashMessage;
      const key = `${el.dataset.flashKind}\u0000${message}`;
      if (!message || this.shownFlash.has(key)) return;
      this.shownFlash.add(key);
      if (takePushedToast(message)) return;
      this.showNotification(el.dataset.flashKind, message);
    });
    this.pushEvent("lv:clear-flash", {});
  },

  showNotification(type, message, persist = false, link = null, linkText = null, duration = 5000, id = null, action = null, linkItem = null) {
    // A toast with this id already up is replaced where it is, without
    // sliding in again.
    const previous = id ? findToast(id) : null;

    // Create notification element
    const notification = document.createElement('div');
    if (id) notification.dataset.toastId = id;
    // Positioning and stacking belong to the region; a toast is just a card in
    // its column, so two of them can never land on top of each other.
    notification.className = `pointer-events-auto w-full p-4 rounded-md shadow-lg transform transition-all duration-300 translate-x-full`;

    // Set color based on type
    const colors = {
      success: 'bg-green-700 text-white',
      error: 'bg-red-600 text-white',
      info: 'bg-blue-600 text-white',
      warning: 'bg-yellow-700 text-white'
    };

    notification.className += ` ${colors[type] || colors.info}`;

    // Escape user-controlled content to prevent XSS
    const safeMessage = escapeHtml(message);
    const safeLinkText = escapeHtml(linkText);

    // Sanitize link URL - only allow http/https protocols
    const safeLink = link && (link.startsWith('http://') || link.startsWith('https://') || link.startsWith('/'))
      ? link
      : null;

    const actionHtml = action && action.label && action.selector ? `
      <div class="mt-2">
        <button type="button" data-toast-action class="inline-flex items-center text-sm font-medium text-white underline hover:no-underline">
          ${escapeHtml(action.label)}
        </button>
      </div>
    ` : '';

    // Build link HTML if provided (with escaped content)
    const linkHtml = safeLink && safeLinkText ? `
      <div class="mt-2">
        <a href="${escapeHtml(safeLink).replace(/"/g, '&quot;').replace(/'/g, '&#39;')}"${linkItem ? ` data-workbench-open="${escapeHtml(linkItem)}"` : ""} class="inline-flex items-center text-sm font-medium text-white underline hover:no-underline">
          ${safeLinkText}
          <svg class="w-3 h-3 ml-1" aria-hidden="true" fill="none" stroke="currentColor" viewBox="0 0 24 24">
            <path stroke-linecap="round" stroke-linejoin="round" stroke-width="2" d="M9 5l7 7-7 7"></path>
          </svg>
        </a>
      </div>
    ` : '';

    // Add content (with escaped message)
    notification.innerHTML = `
      <div class="flex items-start">
        <div class="flex-1">
          <p class="text-sm font-medium">${safeMessage}</p>
          ${linkHtml}
          ${actionHtml}
        </div>
        <button type="button" aria-label="Dismiss notification" class="ml-4 text-white hover:text-gray-200" data-toast-dismiss>
          <svg class="w-4 h-4" aria-hidden="true" fill="none" stroke="currentColor" viewBox="0 0 24 24">
            <path stroke-linecap="round" stroke-linejoin="round" stroke-width="2" d="M6 18L18 6M6 6l12 12"></path>
          </svg>
        </button>
      </div>
    `;

    // Errors carry their own role="alert" so they interrupt; a nested live
    // region wins over its container. Everything else is announced by the
    // polite region itself — giving those a role="status" of their own would
    // just be a second live region saying the same thing.
    if (type === "error") {
      notification.setAttribute("role", "alert");
    }

    // A listener, not an inline onclick: the CSP allows no inline handlers.
    notification.querySelector("[data-toast-dismiss]")
      .addEventListener("click", () => notification.remove());

    const actionButton = notification.querySelector("[data-toast-action]");
    if (actionButton) {
      actionButton.addEventListener("click", () => {
        let target = null;
        try { target = document.querySelector(action.selector); } catch (_e) { target = null; }
        if (!target) return;
        target.scrollIntoView({ behavior: "smooth", block: "center" });
        target.classList.remove("editing-flash");
        // Restart the animation even when it already ran on this element.
        void target.offsetWidth;
        target.classList.add("editing-flash");
        setTimeout(() => target.classList.remove("editing-flash"), 2600);
      });
    }

    if (previous) {
      clearTimeout(previous._toastTimer);
      notification.classList.remove('translate-x-full');
      notification.classList.add('translate-x-0');
      previous.replaceWith(notification);
    } else {
      ensureToastRegion().appendChild(notification);

      // Animate in
      setTimeout(() => {
        notification.classList.remove('translate-x-full');
        notification.classList.add('translate-x-0');
      }, 10);
    }

    // Only auto-remove if not persistent
    if (!persist) {
      notification._toastTimer = setTimeout(() => dismissToast(notification), duration);
    }

    return notification; // Return the notification element so we can remove it later
  }
};

// Universal Copy Hook for copying content
const CopyContent = {
  mounted() {
    this.el.addEventListener("click", () => {
      let textContent = "";
      
      // Check for different data attributes to determine what to copy
      // hasAttribute, not dataset: HEEx renders a boolean attribute bare, so
      // dataset.copyKv is "" — falsy — and this branch would be skipped while
      // looking present in the markup.
      if (this.el.hasAttribute("data-copy-kv")) {
        // Rebuild from the rendered rows of the enclosing key/value list.
        //
        // The alternative is data-copy-text, which means every key and value
        // travels twice: once as the rows the user reads, once inside the
        // attribute. Request headers run to ~4 KB at p90 and query params to
        // ~8 KB, and these lists sit inside a LiveView stream, which keeps no
        // fingerprints — so the duplicate is re-sent in full on every expand.
        //
        // The rows already match the clipboard format one-to-one: a multi-value
        // header renders one row per value, which is one line per value. The
        // separators are declared on the list because they differ — headers
        // join "key: value" with newlines, query params "key=value" with "&".
        //
        // textContent is used verbatim, never trimmed: some query-param values
        // legitimately end in whitespace, and trimming would quietly change
        // what the user pastes. That is why the key and value are rendered
        // tight against their tags.
        const list = this.el.closest("[data-kv-list]");

        if (!list) {
          console.error("No [data-kv-list] found for copy button", this.el.id);
          return;
        }

        const pairSep = list.dataset.copyPairSep ?? ": ";
        const lineSep = list.dataset.copyLineSep ?? "\n";

        textContent = [...list.querySelectorAll("[data-kv-key]")]
          .map((key) => {
            const value = key.parentElement.querySelector("[data-kv-value]");
            return key.textContent + pairSep + (value ? value.textContent : "");
          })
          .join(lineSep);
      } else if (this.el.dataset.copyText) {
        // Direct text provided
        textContent = this.el.dataset.copyText;
      } else if (this.el.dataset.copySelector) {
        // Find element by selector and copy its content. A form field
        // (a textarea the user edits) copies its current value: its
        // textContent is only the text it was first rendered with.
        const targetElement = document.querySelector(this.el.dataset.copySelector);
        if (targetElement) {
          textContent =
            targetElement instanceof HTMLTextAreaElement ||
            targetElement instanceof HTMLInputElement
              ? targetElement.value
              : targetElement.textContent || targetElement.innerText;
        } else {
          console.error('Element not found:', this.el.dataset.copySelector);
          return;
        }
      } else if (this.el.dataset.containerId) {
        // Find pre element within container (for body content)
        const container = document.getElementById(this.el.dataset.containerId);
        if (container) {
          const preElement = container.querySelector('pre');
          if (preElement) {
            textContent = preElement.textContent || preElement.innerText;
          } else {
            console.error('No pre element found in container');
            return;
          }
        } else {
          console.error('Container not found:', this.el.dataset.containerId);
          return;
        }
      }
      
      if (textContent) {
        navigator.clipboard.writeText(textContent)
          .then(() => {
            // Show success feedback. A click while the check still shows
            // only restarts its timer: the button's own icon was saved by
            // the first click, and saving again would save the check.
            if (this.resetTimer) {
              clearTimeout(this.resetTimer);
            } else {
              this.originalHTML = this.el.innerHTML;
              // The check takes the size of the icon it replaces, so a
              // small button does not grow for the two seconds it shows.
              const icon = this.el.querySelector('[class*="hero-"]');
              const size = icon
                ? [...icon.classList].filter((c) => /^[wh]-/.test(c)).join(" ")
                : "w-4 h-4";
              this.el.innerHTML = '<svg class="' + size + '" fill="currentColor" viewBox="0 0 20 20"><path fill-rule="evenodd" d="M16.707 5.293a1 1 0 010 1.414l-8 8a1 1 0 01-1.414 0l-4-4a1 1 0 011.414-1.414L8 12.586l7.293-7.293a1 1 0 011.414 0z" clip-rule="evenodd"></path></svg>';
            }

            this.resetTimer = setTimeout(() => {
              this.el.innerHTML = this.originalHTML;
              this.resetTimer = null;
            }, 2000);
          })
          .catch(err => {
            console.error('Failed to copy content:', err);
          });
      }
    });
  }
};

// Unified CopyContent hook is used for all copy functionality
// Old ClipboardHook and CopyBodyContentHook have been removed

const AddLabel = {
  mounted() {
    const keyInput = this.el.querySelector('[data-role="key"]');
    const valueInput = this.el.querySelector('[data-role="value"]');
    const addBtn = this.el.querySelector('[data-role="add"]');
    const target = this.el.dataset.target;

    const submit = () => {
      const key = keyInput.value.trim();
      const value = valueInput.value.trim();
      if (key && value) {
        this.pushEventTo(target, "add_label", { key, value });
        keyInput.value = "";
        valueInput.value = "";
        keyInput.focus();
      }
    };

    addBtn.addEventListener("click", submit);
    keyInput.addEventListener("keydown", (e) => { if (e.key === "Enter") { e.preventDefault(); submit(); } });
    valueInput.addEventListener("keydown", (e) => { if (e.key === "Enter") { e.preventDefault(); submit(); } });
  }
};

// Overflow Tabs Hook - dynamically shows tabs that fit and puts rest in dropdown
const OverflowTabs = {
  mounted() {
    this.resizeObserver = null;
    this.pendingFrame = null;
    this.lastMeasuredWidth = null;
    this.setupTabs();

    // Re-calculate on resize. The calculation measures the tabs by unhiding
    // them all and then hides the ones that do not fit, so it resizes the very
    // element being observed. Doing that synchronously inside the callback is
    // what makes a browser report "ResizeObserver loop completed with
    // undelivered notifications", so the work is deferred to the next frame
    // and skipped when the width the layout depends on has not moved.
    this.resizeObserver = new ResizeObserver(() => {
      this.scheduleOverflow();
    });
    this.resizeObserver.observe(this.el);

    // Initial calculation after a small delay to ensure rendering is complete
    setTimeout(() => this.calculateOverflow(), 50);
  },

  updated() {
    // Re-setup tabs since DOM changed
    this.setupTabs();
    // The tab set itself may have changed, so this recalculates unconditionally
    // rather than going through the width guard in scheduleOverflow.
    setTimeout(() => this.calculateOverflow(), 50);
  },

  destroyed() {
    if (this.pendingFrame) {
      cancelAnimationFrame(this.pendingFrame);
      this.pendingFrame = null;
    }
    if (this.resizeObserver) {
      this.resizeObserver.disconnect();
    }
  },

  scheduleOverflow() {
    if (this.pendingFrame) return;

    this.pendingFrame = requestAnimationFrame(() => {
      this.pendingFrame = null;

      const width = this.nav ? this.nav.offsetWidth : this.el.offsetWidth;
      // A notification raised by our own show/hide pass carries no new
      // information: only the available width changes what fits.
      if (width === this.lastMeasuredWidth) return;

      this.calculateOverflow();
    });
  },

  setupTabs() {
    this.nav = this.el.querySelector('[data-tabs-nav]');
    this.moreButton = this.el.querySelector('[data-more-button]');
    this.moreMenu = this.el.querySelector('[data-more-menu]');
    this.tabs = Array.from(this.el.querySelectorAll('[data-tab-item]'));
    this.menuTabs = Array.from(this.el.querySelectorAll('[data-menu-tab-item]'));
  },

  calculateOverflow() {
    if (!this.nav || !this.moreButton || this.tabs.length === 0) {
      this.setupTabs();
      if (!this.nav || !this.moreButton || this.tabs.length === 0) return;
    }

    // First: show all tabs to measure them
    this.tabs.forEach(tab => tab.classList.remove('hidden'));
    this.moreButton.classList.add('hidden');
    this.menuTabs.forEach(tab => tab.classList.add('hidden'));

    const navWidth = this.nav.offsetWidth;
    this.lastMeasuredWidth = navWidth;
    const moreButtonWidth = 40; // Reserve space for dropdown button
    let totalTabsWidth = 0;

    // Get actual gap from computed styles
    const computedStyle = window.getComputedStyle(this.nav);
    const gap = parseFloat(computedStyle.columnGap) || 12; // fallback to 12px

    // Measure total width of all tabs
    this.tabs.forEach(tab => {
      totalTabsWidth += tab.offsetWidth + gap;
    });

    // If all tabs fit, we're done - show them all
    if (totalTabsWidth <= navWidth) {
      return;
    }

    // Tabs don't fit - need overflow handling
    // The width the classes go by (`sm:`), under which More has no word.
    // `innerWidth` is wider than that on a phone whose page scrolls sideways.
    const isMobile = !window.matchMedia("(width >= 40rem)").matches;

    // On mobile with overflow: show only active tab + dropdown
    if (isMobile) {
      this.tabs.forEach(tab => tab.classList.add('hidden'));

      // `alternera-tab-active` is the tab bar's own mark; the colour classes
      // are what a hand-built bar may still carry.
      const activeTab = this.tabs.find(tab =>
        tab.classList.contains('alternera-tab-active') ||
        tab.classList.contains('border-blue-500') ||
        tab.classList.contains('text-blue-600')
      );
      if (activeTab) {
        activeTab.classList.remove('hidden');
      }

      this.moreButton.classList.remove('hidden');
      this.menuTabs.forEach(tab => tab.classList.remove('hidden'));
      return;
    }

    // Desktop with overflow: show as many tabs as fit + "More" dropdown
    let usedWidth = 0;
    let overflowStartIndex = -1;

    for (let i = 0; i < this.tabs.length; i++) {
      const tabWidth = this.tabs[i].offsetWidth + gap;

      if (usedWidth + tabWidth + moreButtonWidth > navWidth && i > 0) {
        overflowStartIndex = i;
        break;
      }
      usedWidth += tabWidth;
    }

    // If we need overflow
    if (overflowStartIndex > 0) {
      // Hide tabs that don't fit
      for (let i = overflowStartIndex; i < this.tabs.length; i++) {
        this.tabs[i].classList.add('hidden');
      }

      // Show corresponding menu items
      for (let i = overflowStartIndex; i < this.menuTabs.length; i++) {
        this.menuTabs[i].classList.remove('hidden');
      }

      // Show the "More" button
      this.moreButton.classList.remove('hidden');

      // Check if active tab is in overflow by checking the hidden tabs for active state
      // (`alternera-tab-active`, the class `<.alternera_tabs>` marks it with).
      let activeOverflowTab = null;
      for (let i = overflowStartIndex; i < this.tabs.length; i++) {
        if (this.tabs[i].classList.contains('alternera-tab-active')) {
          activeOverflowTab = this.tabs[i];
          break;
        }
      }

      const buttonLabel = this.moreButton.querySelector('[data-more-label]');
      const moreButtonInner = this.moreButton.querySelector('button');

      if (buttonLabel) {
        if (activeOverflowTab) {
          buttonLabel.textContent = activeOverflowTab.textContent.trim();
          // The button is an `alternera-tab`: the active look is its own
          // class. Colour utilities added here would outrank the class's
          // `dark:` colours (it sits in the components layer) and left the
          // idle label at 3:1 contrast on the dark theme.
          moreButtonInner?.classList.add('alternera-tab-active');
        } else {
          buttonLabel.textContent = 'More';
          moreButtonInner?.classList.remove('alternera-tab-active');
        }
      }
    }
  }
};

// Returns an action <select> to its placeholder after it fires.
//
// A picker like "Add condition..." is a verb, not a field: the server assign
// behind it is a constant, so LiveView diffs the markup as unchanged and never
// patches the browser's own selection back. Without this, choosing the same
// option twice in a row produced no change event at all and silently did
// nothing.
const ResetSelect = {
  mounted() {
    this.el.addEventListener("change", () => {
      // After LiveView's own change listener has read the value and pushed it.
      requestAnimationFrame(() => {
        this.el.selectedIndex = 0;
      });
    });
  }
};

// Anything the keyboard can land on. `[tabindex="-1"]` is deliberately absent:
// it is programmatically focusable but not part of the tab sequence, so it is
// not where a dialog should open.
const FOCUSABLE_SELECTOR = [
  "a[href]",
  "area[href]",
  "button:not([disabled])",
  "input:not([disabled]):not([type='hidden'])",
  "select:not([disabled])",
  "textarea:not([disabled])",
  "iframe",
  "[contenteditable]",
  "[tabindex]:not([tabindex='-1'])"
].join(", ");

// Focus management for alternera_modal.
//
// The dialog declares `aria-modal="true"`, which tells assistive tech the rest
// of the page is unavailable — so the keyboard has to actually honour that.
// Tab containment is focus_wrap's job (see alternera_core_components.ex); this
// hook owns the two ends: moving focus into the dialog on open, and returning
// it to whatever opened the dialog on close. Without it, focus stayed on the
// trigger behind the overlay and tabbed straight out into a page the screen
// reader had already been told to ignore.
// The control the user last acted on. A modal opens on a server round trip, and
// by the time the hook mounts the patch may already have taken focus off the
// trigger, leaving document.activeElement as <body> with nothing to go back to.
let lastActivatedControl = null;

const rememberActivation = (event) => {
  const control = event.target.closest?.(
    "button, a[href], [role='button'], input, select, textarea"
  );

  if (control) lastActivatedControl = control;
};

document.addEventListener("mousedown", rememberActivation, true);
document.addEventListener("keydown", rememberActivation, true);

const ModalFocus = {
  mounted() {
    // Usually the button that opened the modal.
    const active = document.activeElement;

    this.returnFocusTo =
      active && active !== document.body ? active : lastActivatedControl;

    // A frame, so the panel's contents exist before we look through them.
    requestAnimationFrame(() => this.focusFirst());
  },

  focusFirst() {
    const panel = document.getElementById(`${this.el.id}-panel`) || this.el;

    // A dialog that is opened to type into names its field
    // (`data-modal-autofocus`): focus goes there, not to the close button
    // that comes first in the panel.
    const wanted = panel.querySelector(
      "[data-modal-autofocus]:not([data-modal-autofocus='false']):not([disabled])"
    );

    if (wanted && wanted.getClientRects().length > 0) {
      wanted.focus();
      return;
    }

    for (const candidate of panel.querySelectorAll(FOCUSABLE_SELECTOR)) {
      // focus_wrap's sentinels are tabbable but aria-hidden; landing on one
      // bounces focus straight back out of the dialog.
      if (candidate.closest('[aria-hidden="true"]')) continue;
      // Rendered? getClientRects is used rather than offsetParent, which is
      // null for position:fixed subtrees even when they are on screen.
      if (candidate.getClientRects().length === 0) continue;

      candidate.focus();
      return;
    }

    // Nothing focusable in the dialog: focus the panel itself so the screen
    // reader's cursor is at least inside it.
    panel.setAttribute("tabindex", "-1");
    panel.focus();
  },

  destroyed() {
    const target = this.returnFocusTo;

    this.returnFocusTo = null;

    // document.body is what activeElement reports when the modal was rendered
    // on page load rather than opened; there is nothing to go back to.
    if (!target || target === document.body) return;
    if (typeof target.focus !== "function") return;

    // Removing the dialog drops focus to <body>, and that lands after this
    // callback — hence the repeat in nested frames, the same shape LiveView's
    // own JS.pop_focus uses for the same reason.
    const restore = () => {
      if (target.isConnected) target.focus();
    };

    restore();
    requestAnimationFrame(() => {
      restore();
      requestAnimationFrame(restore);
    });
  }
};

// Hook to prettify JSON, XML, and HTML in textareas
const PrettifyJson = {
  mounted() {
    // Listen for custom prettify event
    this.el.addEventListener("prettify-json", () => {
      const content = this.el.value;

      if (!content.trim()) {
        return;
      }

      try {
        // JSON.parse only checks validity; the output is the original text
        // re-indented, so numbers, escapes and key order are untouched.
        JSON.parse(content);
        this.el.value = reindentJson(content);

        // Trigger change event so LiveView knows the value changed
        this.el.dispatchEvent(new Event('input', { bubbles: true }));
      } catch (e) {
        // If it's not valid JSON, try to fix common issues
        try {
          // Remove trailing commas
          let fixed = content.replace(/,(\s*[}\]])/g, '$1');
          JSON.parse(fixed);
          this.el.value = reindentJson(fixed);
          this.el.dispatchEvent(new Event('input', { bubbles: true }));
        } catch (e2) {
          // Not valid JSON, try XML or HTML
          const trimmedContent = content.trim();
          if (trimmedContent.startsWith('<')) {
            try {
              const formatted = this.formatXmlOrHtml(trimmedContent);
              this.el.value = formatted;
              this.el.dispatchEvent(new Event('input', { bubbles: true }));
            } catch (e3) {
              // XML/HTML formatting failed, keep original content
              console.error('Failed to format content:', e3.message);
            }
          }
        }
      }
    });
  },

  formatXmlOrHtml(content) {
    // Simple XML/HTML formatter
    let formatted = content;

    // Preserve XML declaration if present
    let xmlDeclaration = '';
    const xmlDeclMatch = content.match(/^<\?xml[^?]*\?>/);
    if (xmlDeclMatch) {
      xmlDeclaration = xmlDeclMatch[0] + '\n';
      formatted = content.substring(xmlDeclMatch[0].length).trim();
    }

    // Remove all whitespace between tags
    formatted = formatted.replace(/>\s+</g, '><');

    // Add line breaks and indentation
    let indent = 0;
    let result = '';
    let inTag = false;
    let inClosingTag = false;
    let tagContent = '';
    let hasTextContent = false;

    for (let i = 0; i < formatted.length; i++) {
      const char = formatted[i];
      const nextChar = formatted[i + 1];

      if (char === '<') {
        // Check if closing tag
        if (nextChar === '/') {
          inClosingTag = true;

          // If previous content was text, don't add newline
          if (!hasTextContent) {
            indent--;
            result += '\n' + '  '.repeat(indent);
          }
          hasTextContent = false;
        } else if (nextChar !== '!' && nextChar !== '?') {
          // Opening tag (not comment or declaration)
          if (result.length > 0) {
            result += '\n' + '  '.repeat(indent);
          }
        } else {
          // Comment or declaration
          if (result.length > 0) {
            result += '\n' + '  '.repeat(indent);
          }
        }
        inTag = true;
        tagContent = char;
      } else if (char === '>') {
        tagContent += char;
        result += tagContent;

        // Check if self-closing tag
        if (tagContent.endsWith('/>') || tagContent.startsWith('<?') || tagContent.startsWith('<!')) {
          // Self-closing, comment, or declaration - no indent change
        } else if (inClosingTag) {
          // Closing tag - indent already decreased
          inClosingTag = false;
        } else {
          // Opening tag - increase indent
          indent++;
        }

        inTag = false;
        tagContent = '';
      } else if (inTag) {
        tagContent += char;
      } else {
        // Text content between tags
        if (char.trim()) {
          result += char;
          hasTextContent = true;
        }
      }
    }

    return xmlDeclaration + result;
  }
};

// Hook to scroll to top when scroll-to-top event is dispatched
const ScrollToTop = {
  mounted() {
    this.el.addEventListener("scroll-to-top", () => {
      this.el.scrollTop = 0;
    });
  }
};

// Page Visibility Hook - detects when browser tab/window is not visible
// Used to pause real-time updates when not actively viewing, allowing process hibernation
//
// Settings (via data attributes):
// - data-pause-on-focus-lost="true" - Also pause when window loses focus (not just tab)
const PageVisibility = {
  mounted() {
    this.isHidden = false;
    // Read setting from data attribute (can be updated dynamically)
    this.pauseOnFocusLost = this.el.dataset.pauseOnFocusLost === "true";

    // Check if page should be considered hidden
    this.checkHidden = () => {
      // Always pause when tab is hidden (switched tabs, minimized)
      if (document.hidden) return true;

      // Optionally pause when window loses focus (app switching)
      if (!document.hasFocus() && this.pauseOnFocusLost) return true;

      return false;
    };

    // These listeners sit on document/window, so they keep firing while the
    // socket is down — a server restart or a dropped connection while the tab
    // sat in the background, then a switch back to it. pushEvent rejects its
    // promise in that state ("LiveView not connected"), which surfaces as an
    // unhandled rejection, so the push is skipped while disconnected and the
    // server is re-synced from reconnected/2 instead. The catch covers the
    // socket dropping between the check and the push.
    this.pushVisibility = (event) => {
      // `liveSocket` is a getter that THROWS when the hook is not attached to a
      // live view, so it can never read as falsy — the guard has to be a
      // try/catch. These listeners sit on document/window and can outlive the
      // hook's attachment, which is exactly when that happens.
      let connected = false;

      try {
        connected = this.liveSocket.isConnected();
      } catch (_error) {
        return;
      }

      if (!connected) return;

      const result = this.pushEvent(event, {});

      if (result && typeof result.catch === "function") {
        result.catch((error) => {
          // The socket dropping between the check and the push is expected and
          // is re-synced by reconnected/0. Anything else is a crash in the
          // server's handler, and swallowing it would hide the tab state and
          // the server drifting apart until the next reconnect.
          if (error && /LiveView not connected/.test(error.message || "")) return;

          console.warn(`PageVisibility: "${event}" was rejected by the server`, error);
        });
      }
    };

    // Send event only if state actually changed
    this.updateVisibility = () => {
      const shouldBeHidden = this.checkHidden();

      if (shouldBeHidden !== this.isHidden) {
        this.isHidden = shouldBeHidden;
        this.pushVisibility(shouldBeHidden ? "tab_hidden" : "tab_visible");
      }
    };

    // Listen for tab visibility changes (switching tabs, minimizing)
    document.addEventListener("visibilitychange", this.updateVisibility);

    // Listen for window focus/blur (switching to another window/app)
    window.addEventListener("focus", this.updateVisibility);
    window.addEventListener("blur", this.updateVisibility);

    // Send initial state
    if (this.checkHidden()) {
      this.isHidden = true;
      this.pushVisibility("tab_hidden");
    }
  },

  // A rejoin re-mounts from fresh assigns, which already say "visible", and any
  // change during the outage was never sent. So only a hidden tab has anything
  // to tell the server — pushing "tab_visible" here would make every reconnect
  // re-run the subscribe-and-refresh path over data the mount just loaded.
  reconnected() {
    this.isHidden = this.checkHidden();

    if (this.isHidden) {
      this.pushVisibility("tab_hidden");
    }
  },

  // Handle updates to the element (e.g., setting changed)
  updated() {
    this.pauseOnFocusLost = this.el.dataset.pauseOnFocusLost === "true";
    this.updateVisibility();
  },

  destroyed() {
    document.removeEventListener("visibilitychange", this.updateVisibility);
    window.removeEventListener("focus", this.updateVisibility);
    window.removeEventListener("blur", this.updateVisibility);
  }
};

// Toggle password/text visibility for sensitive inputs
const TogglePasswordVisibility = {
  mounted() {
    this.el.addEventListener("click", (e) => {
      e.preventDefault();
      const targetId = this.el.dataset.target;
      const input = document.getElementById(targetId);
      if (input) {
        const eyeClosed = this.el.querySelector(".eye-closed");
        const eyeOpen = this.el.querySelector(".eye-open");

        if (input.type === "password") {
          input.type = "text";
          if (eyeClosed) eyeClosed.classList.add("hidden");
          if (eyeOpen) eyeOpen.classList.remove("hidden");
        } else {
          input.type = "password";
          if (eyeClosed) eyeClosed.classList.remove("hidden");
          if (eyeOpen) eyeOpen.classList.add("hidden");
        }
      }
    });
  }
};

// One id per browser tab, so the Search page can keep its results across a
// trip to another page without two tabs overwriting each other. sessionStorage
// is per tab, so the id survives moving between pages, including the moves
// that are full page loads rather than live navigation. A reload is the
// exception: it asks for the page afresh, so it gets a new id and nothing is
// restored, and the id it replaced is sent along so the server can drop what
// that one held.
//
// A duplicated tab is the other exception. The browser copies sessionStorage
// into it, id and all, and two open tabs sharing an id would overwrite each
// other's results. So every page marks the tab live while it is open and
// clears the mark as it unloads: a page that finds the mark already set was
// copied from a tab that is still open, and takes an id of its own, without
// handing the copied one over for dropping, since that one still belongs to
// the original. A tab whose page died without unloading finds a stale mark
// too, and only loses its cache for it.
//
// No id (storage blocked, or randomUUID missing outside a secure context)
// just means no cache.
const TAB_ID_KEY = "rp:tab-id";
const TAB_LIVE_KEY = "rp:tab-live";

function browserTab() {
  try {
    const [navigation] = performance.getEntriesByType("navigation");
    const reloaded = navigation && navigation.type === "reload";
    const duplicated = sessionStorage.getItem(TAB_LIVE_KEY) === "1";
    const stored = sessionStorage.getItem(TAB_ID_KEY);
    sessionStorage.setItem(TAB_LIVE_KEY, "1");
    if (stored && !reloaded && !duplicated) return { id: stored, replaced: null };

    const id = crypto.randomUUID();
    sessionStorage.setItem(TAB_ID_KEY, id);
    return { id, replaced: reloaded && !duplicated ? stored : null };
  } catch (_e) {
    return { id: null, replaced: null };
  }
}

function markTabLive(live) {
  try {
    if (live) {
      sessionStorage.setItem(TAB_LIVE_KEY, "1");
    } else {
      sessionStorage.removeItem(TAB_LIVE_KEY);
    }
  } catch (_e) {
    // No storage means no cache; see browserTab().
  }
}

// pagehide rather than unload: it also fires when the page goes into the
// back/forward cache, and pageshow puts the mark back if it returns from there.
window.addEventListener("pagehide", () => markTabLive(false));
window.addEventListener("pageshow", () => markTabLive(true));

const csrfToken = document
  .querySelector("meta[name='csrf-token']")
  .getAttribute("content");
const browserTabInfo = browserTab();
// A form that tells the server nothing until it is sent (`data-keep-typed`)
// keeps what is typed in it when the page is drawn again for another reason,
// such as someone else's change to a request: a field takes the server's
// value only where the server changed it.
const liveSocket = new LiveSocket("/live", Socket, {
  params: {
    _csrf_token: csrfToken,
    // Left out rather than sent as null, so nothing on the server can read a
    // "null" string as an id.
    ...(browserTabInfo.id && { tab_id: browserTabInfo.id }),
    ...(browserTabInfo.replaced && { replaced_tab_id: browserTabInfo.replaced }),
  },
  dom: { onBeforeElUpdated: keepTyped },
  hooks: {
    ...colocatedHooks,
    ...pluginHooks,
    ...MishkaComponents,
    ScrollToTop,
    Download: DownloadHook,
    RowExpander: RowExpander,
    ServerRowExpander: ServerRowExpander,
    BodyDisplay: BodyDisplay,
    Notification: NotificationHook,
    CopyContent: CopyContent,
    InlineEdit,
    ProseEdit,
    NextStepBar,
    SavedMark,
    PictureExport,
    PictureSetting,
    PageSections: PageSections,
    UnsavedGuard: UnsavedGuard,
    LeaveGuard,
    ModalFocus: ModalFocus,
    Workbench: Workbench,
    WorkbenchSplit: WorkbenchSplit,
    ResetSelect: ResetSelect,
    SortableConditions: SortableConditions,
    SortableNodes: SortableNodes,
    SortableGroupBy: SortableGroupBy,
    SortableColumns: SortableColumns,
    AddLabel: AddLabel,
    SortableSteps: SortableSteps,
    PrettifyJson: PrettifyJson,
    TimelineChart: TimelineChart,
    FitPeriodLabel: FitPeriodLabel,
    MermaidDiagram: MermaidDiagram,
    LuaEditor: LuaEditor,
    ApiDocs: ApiDocs,
    EditorFind: EditorFind,
    YamlText: YamlText,
    LayoutAddress: LayoutAddress,
    TouchedFields: TouchedFields,
    TimeAddress: TimeAddress,
    EditorColumns: EditorColumns,
    EditingFocus: EditingFocus,
    RememberCollapse: RememberCollapse,
    ChangesView: ChangesView,
    PipelineFolds: PipelineFolds,
    FlowCanvas: FlowCanvas,
    FlowBoxClamp: FlowBoxClamp,
    TemplateValues: TemplateValues,
    ListChangeMarks: ListChangeMarks,
    DocsHash: DocsHash,
    AssistantTranscript: AssistantTranscript,
    AssistantInput: AssistantInput,
    AssistantPlace: AssistantPlace,
    StepsScrollAnchor: StepsScrollAnchor,
    OverflowTabs: OverflowTabs,
    ReplayLayout: ReplayLayout,
    ReplaySend: ReplaySend,
    ResetPicker: ResetPicker,
    AccessPicker: AccessPicker,
    FileDragHint: FileDragHint,
    TogglePasswordVisibility: TogglePasswordVisibility,
    PageVisibility: PageVisibility,
    ResizableTable: ResizableTable,
    LayoutTable: LayoutTable,
    TreeRecursiveToggle: TreeRecursiveToggle,
    CollapseLabel: CollapseLabel,
    CollapseLabelContainer: CollapseLabelContainer,
    ActionsDropdown: ActionsDropdown,
    AppSidebar: AppSidebar,
    ConnectionTimer: ConnectionTimer,
    PendingTimer: PendingTimer,
    ObservatoryChart: ObservatoryChart,
    CommandPalette: CommandPaletteHook,
    TenantSwitcher: TenantSwitcherHook,
    AdvancedSearchTab: AdvancedSearchTab,
    LiveOutput: {
      mounted() {
        this._userScrolled = false;
        this.el.addEventListener("scroll", () => {
          const atBottom =
            this.el.scrollHeight - this.el.scrollTop - this.el.clientHeight < 30;
          this._userScrolled = !atBottom;
        });
        this.handleEvent("append_output", ({ run_id, text }) => {
          if (this.el.dataset.runId === run_id) {
            this.el.insertAdjacentText("beforeend", text);
            if (!this._userScrolled) {
              this.el.scrollTop = this.el.scrollHeight;
            }
          }
        });
        // Auto-scroll to bottom on mount
        this.el.scrollTop = this.el.scrollHeight;
      },
    },
  },
});
// Show progress bar on live navigation and form submits
topbar.config({
  barColors: {
    0: "#29d",
  },
  shadowColor: "rgba(0, 0, 0, .3)",
});
// The "new version" strip's Reload — see AlterneraWeb.StaticVersion.
window.addEventListener("rp:reload", () => window.location.reload());
window.addEventListener("phx:page-loading-start", (_info) => topbar.show(300));
window.addEventListener("phx:page-loading-stop", (_info) => topbar.hide());

// Toggle the chevron-spinner on a pending exchange row whose expansion is
// queued until the response arrives. Added on click; removed when the row
// is patched on completion or when the user collapses a still-pending row.
// If the chevron is already close to the 90° "home" position, remove
// immediately; otherwise wait for the current spin iteration to finish so
// it lands smoothly at 90° (no mid-lap snap).
// A peek at a masked value (the eye beside it), and hiding it again.
//
// The server answers the click with this event rather than by drawing the
// row again. A row of a stream that is inserted again is morphed back to
// what the server renders, which throws away everything the page did to it
// since: a body switched to Raw or to its expanded nested form (BodyDisplay
// rewrites the pane and its buttons), an opened <details>, the scroll
// position of a header list. The row changes height and the page moves.
// Here only the value and its button change.
//
//   ref       the value, as the button names it (phx-value-row)
//   shown     whether the stored value is what is drawn now
//   text      the value cell's text (or `html`, rendered by the server)
//   copy_id   a copy button that carries the value, with `copy_text`
//
// The same elements are rendered by the server whenever the row is drawn
// again for a reason of its own, from what the page holds as peeked at, so
// the two agree.
const PEEK_LABELS = { show: "Show value", hide: "Hide value" };
const PEEK_EVENTS = { show: "reveal_masked_value", hide: "hide_masked_value" };

// The pipeline editor added a node (`PipelinesLive.Editor.scroll_to_node/2`):
// bring its card into view once the patch that drew it has landed. The
// card may arrive a frame or two after the event (the component's patch
// and the step editor's own mount), so look for it over a few frames.
// `block: "center"` keeps the card clear of the sticky section header.
// With `flash: true` (a `?step=` link, spec 058 R2) the card also rings
// once, so the eye finds it.
window.addEventListener("phx:pipeline_scroll_to_node", (e) => {
  const { key, flash } = e.detail;
  if (typeof key !== "string") return;
  scrollToWhenDrawn(`[data-node-key="${CSS.escape(key)}"]`, flash === true);
});

// A section list that jumps to its sections (the Workbench's client
// editor): `JS.dispatch("alternera:scroll-into-view", to: "#section")`
// fires on the section, which brings itself to the top of whatever
// scrolls it (the Workbench frame's body).
window.addEventListener("alternera:scroll-into-view", (e) => {
  if (e.target instanceof Element) e.target.scrollIntoView({ behavior: "smooth", block: "start" });
});

// The × of a filter's chip (`AlterneraFilterPanel`, a filter folded under
// More filters): empty the field in the form the event is sent to, and let
// the form's own `phx-change` post it. Only the browser knows a field's
// empty value: a select goes back to its first option, checkboxes to none.
window.addEventListener("alternera:clear-filter", (e) => {
  const form = e.target;
  if (!(form instanceof HTMLFormElement)) return;
  let last = null;
  form.querySelectorAll(`[name="${CSS.escape(e.detail.name)}"]`).forEach((field) => {
    if (field.type === "hidden") return;
    if (field.type === "checkbox" || field.type === "radio") field.checked = false;
    else if (field instanceof HTMLSelectElement) field.selectedIndex = 0;
    else field.value = "";
    last = field;
  });
  if (last) last.dispatchEvent(new Event("input", { bubbles: true }));
});

// Closing a viewer modal that a click opened (spec 066). The click added a
// history entry carrying the modal's URL parameter; going back removes it,
// so Back after closing lands where the user was before opening instead of
// on a second copy of the same view, as replacing the entry would leave.
// The popstate reaches handle_params, which finds the modal already closed.
window.addEventListener("phx:history:back", () => history.back());

// Scroll to an element once it is drawn, trying for ~30 frames, and
// optionally ring it with the shared editing flash.
function scrollToWhenDrawn(selector, flash) {
  let tries = 0;
  const look = () => {
    let target = null;
    try { target = document.querySelector(selector); } catch (_e) { return; }
    if (target) {
      target.scrollIntoView({ behavior: "smooth", block: "center" });
      if (flash) {
        target.classList.remove("editing-flash");
        void target.offsetWidth;
        target.classList.add("editing-flash");
        setTimeout(() => target.classList.remove("editing-flash"), 2600);
      }
    } else if (tries++ < 30) {
      requestAnimationFrame(look);
    }
  };
  requestAnimationFrame(look);
}

// The assistant's links and proposals (spec 058): a page brings an element
// into view by its DOM id (`?group=` on the tenant settings tab, a form the
// assistant filled).
// A turn of the assistant changed something the page may show
// (`AssistantHook`): the page mounts again at its own URL, as a reload would,
// unless something on it holds unsaved changes (an `UnsavedGuard` is drawn
// only then). A guard marked `data-reload-only` (a Workbench tab's changes,
// which outlive a navigation) does not hold it back.
//
// Attachments waiting above the assistant's message box (a screenshot pasted
// while the turn ran) live in this page's upload, and mounting the page
// again drops them: the refresh waits until they have gone with a message
// (`assistant:sent`).
let assistantRefreshHeld = false;

function assistantRefresh() {
  if (
    document.querySelector(
      '[phx-hook="UnsavedGuard"]:not([data-reload-only]), [phx-hook="LeaveGuard"]',
    )
  )
    return;
  if (document.querySelector("#assistant-sidebar [data-attachment-entry]")) {
    assistantRefreshHeld = true;
    return;
  }
  assistantRefreshHeld = false;
  liveSocket.js().navigate(window.location.href, { replace: true });
}

window.addEventListener("phx:assistant:refresh", assistantRefresh);
window.addEventListener("phx:assistant:sent", () => {
  // After the patch that takes the sent attachments out of the box.
  if (assistantRefreshHeld) setTimeout(assistantRefresh, 0);
});

// A request page's link to a place on a tab (Before you approve): the
// server patches to the tab with `?at=<id>` and pushes this with the render
// that draws it.
window.addEventListener("phx:request:scroll_to", (e) => {
  const { id } = e.detail;
  if (typeof id !== "string") return;
  scrollToWhenDrawn(`#${CSS.escape(id)}`, true);
});

window.addEventListener("phx:assistant:scroll_to", (e) => {
  const { id } = e.detail;
  if (typeof id !== "string") return;
  scrollToWhenDrawn(`#${CSS.escape(id)}`, true);
});

// Escape in Find a setting empties the box, which brings the page back. Not a
// phx-keydown: that shares the box's debounce, so the next key pressed would
// drop a search still waiting to be sent.
document.addEventListener("keydown", (e) => {
  if (e.key !== "Escape" || e.target.id !== "settings-find-input" || !e.target.value) return;
  e.preventDefault();
  e.target.value = "";
  e.target.dispatchEvent(new Event("input", { bubbles: true }));
});

// The box is emptied here: LiveView leaves a focused input's value alone.
window.addEventListener("phx:settings:find_clear", () => {
  const box = document.getElementById("settings-find-input");
  if (box) box.value = "";
});

// Fields of a form the assistant filled (spec 058 R4) carry the
// `assistant-filled` class until the user edits them, saves or cancels. Set
// through LiveView's own JS commands (`execJS`), which keep a class across
// the server's patches; a plain classList change would be undone by the
// next render of the form.
const ASSISTANT_FILLED = "assistant-filled";

function assistantFieldsOf(form, names) {
  return names.flatMap((name) => [
    ...form.querySelectorAll(`[name="form[${CSS.escape(name)}]"], [name="form[${CSS.escape(name)}][]"]`),
  ]);
}

function setAssistantFilled(el, on) {
  const op = on ? "add_class" : "remove_class";
  liveSocket.execJS(el, JSON.stringify([[op, { names: [ASSISTANT_FILLED] }]]));
}

window.addEventListener("phx:assistant:mark_filled", (e) => {
  const { form: formId, names } = e.detail;
  if (typeof formId !== "string" || !Array.isArray(names)) return;
  let tries = 0;
  const mark = () => {
    const form = document.getElementById(formId);
    if (!form) {
      if (tries++ < 30) requestAnimationFrame(mark);
      return;
    }
    for (const field of assistantFieldsOf(form, names)) {
      setAssistantFilled(field, true);
      field.addEventListener("input", () => setAssistantFilled(field, false), { once: true });
    }
  };
  requestAnimationFrame(mark);
});

window.addEventListener("phx:assistant:clear_filled", (e) => {
  const { form: formId } = e.detail;
  const form = typeof formId === "string" && document.getElementById(formId);
  if (!form) return;
  for (const field of form.querySelectorAll(`.${ASSISTANT_FILLED}`)) {
    setAssistantFilled(field, false);
  }
});

window.addEventListener("phx:peek_value", (e) => {
  const { ref, shown, text, html, copy_id: copyId, copy_text: copyText } = e.detail;
  if (typeof ref !== "string") return;

  const named = (attr) =>
    Array.from(document.querySelectorAll(`[${attr}]`)).filter(
      (el) => el.getAttribute(attr) === ref
    );

  named("data-peek-value").forEach((el) => {
    if (typeof html === "string") {
      el.innerHTML = html;
    } else if (typeof text === "string") {
      el.textContent = text;
    }

    // The classes a masked value is drawn in (the red of the mask token).
    (el.dataset.maskedClass || "")
      .split(" ")
      .filter(Boolean)
      .forEach((name) => el.classList.toggle(name, !shown));
  });

  if (copyId && typeof copyText === "string") {
    const copy = document.getElementById(copyId);
    if (copy) copy.setAttribute("data-copy-text", copyText);
  }

  // One button, switched; replacing it would take the keyboard focus with it.
  named("phx-value-row").forEach((button) => {
    if (!button.hasAttribute("data-peek")) return;
    const state = shown ? "hide" : "show";

    button.setAttribute("data-peek", state);
    button.setAttribute("phx-click", PEEK_EVENTS[state]);
    button.setAttribute("title", PEEK_LABELS[state]);
    button.setAttribute("aria-label", PEEK_LABELS[state]);
  });
});

window.addEventListener("phx:mark_row_expand_queued", (e) => {
  const { id, queued } = e.detail || {};
  if (!id) return;
  const row = document.querySelector(`[data-row-id="${CSS.escape(String(id))}"]`);
  if (!row) return;
  if (queued) {
    row.classList.add("row-expand-queued");
    return;
  }
  if (!row.classList.contains("row-expand-queued")) return;
  const chevron = row.querySelector(".expand-chevron-slot [class*='hero-chevron']");
  if (!chevron) {
    row.classList.remove("row-expand-queued");
    return;
  }
  // If the chevron is already close to its 90° rest position, stop now.
  const angleFromNinety = chevronAngleDeltaFrom90(chevron);
  if (angleFromNinety !== null && angleFromNinety <= 15) {
    row.classList.remove("row-expand-queued");
    return;
  }
  // Mid-lap: wait for the current iteration to finish so the chevron lands
  // at 90° before the class is removed.
  const finish = () => row.classList.remove("row-expand-queued");
  chevron.addEventListener("animationiteration", finish, { once: true });
  // Safety net: if no iteration event fires within ~1.2s, clear anyway.
  setTimeout(() => {
    chevron.removeEventListener("animationiteration", finish);
    row.classList.remove("row-expand-queued");
  }, 1200);
});

// Returns the angular distance (0–180°) between the chevron's current
// rotation and the 90° rest position, or null if we couldn't read it.
function chevronAngleDeltaFrom90(chevron) {
  const transform = getComputedStyle(chevron).transform;
  if (!transform || transform === "none") return null;
  // matrix(a, b, c, d, tx, ty) — for 2D rotate: angle = atan2(b, a)
  const match = transform.match(/^matrix\(\s*([-\d.]+),\s*([-\d.]+),/);
  if (!match) return null;
  const a = parseFloat(match[1]);
  const b = parseFloat(match[2]);
  const degrees = (Math.atan2(b, a) * 180) / Math.PI;
  const diff = Math.abs(((degrees - 90 + 540) % 360) - 180);
  return 180 - diff;
}

// Fires before the row-expanded class is toggled. If the row is about to
// collapse (currently expanded) AND has a running spin animation, commit
// its current computed transform to inline style and cancel the animation
// now — so once row-expanded is removed, the rotation-transition picks up
// from the captured transform and animates back to 0° smoothly. We also
// remove row-expand-queued here so the chevron stops spinning immediately
// instead of waiting for the server's round-trip.
// Fills in a tooltip from the element's own text the first time it is hovered.
// Used where the title would otherwise duplicate visible text on the wire —
// a truncated URL in a table row costs its own length twice per inserted row
// otherwise, for a tooltip most rows never show.
document.addEventListener(
  "mouseover",
  (e) => {
    const el = e.target.closest?.("[data-title-from-text]");
    if (!el || el.hasAttribute("title")) return;
    el.setAttribute("title", el.textContent.trim());
  },
  { passive: true }
);

window.addEventListener("rp:before-toggle", (e) => {
  const row = e.target;
  if (!row || !row.classList) return;
  // Only act on collapse (pre-toggle state: currently expanded).
  if (!row.classList.contains("row-expanded")) return;
  if (!row.classList.contains("row-expand-queued")) return;
  const chevron = row.querySelector(".expand-chevron-slot [class*='hero-chevron']");
  if (!chevron) return;
  const animations = chevron.getAnimations?.() || [];
  animations.forEach((a) => {
    try {
      a.commitStyles();
      a.cancel();
    } catch (_e) {
      /* ignore — browser may throw if animation already finished */
    }
  });
  row.classList.remove("row-expand-queued");
  requestAnimationFrame(() => {
    chevron.style.transform = "";
  });
});
// connect if there are any LiveViews on the page
liveSocket.connect();
ensureToastRegion();
initKeyboardShortcuts();
initLiveLinkUrls();
initAssistantPlace();
initAskAssistant();
initPlaceHighlight();
// expose liveSocket on window for web console debug logs and latency simulation:
// >> liveSocket.enableDebug()
// >> liveSocket.enableLatencySim(1000)  // enabled for duration of browser session
// >> liveSocket.disableLatencySim()
window.liveSocket = liveSocket;

// The lines below enable quality of life phoenix_live_reload
// development features:
//
//     1. stream server logs to the browser console
//     2. click on elements to jump to their definitions in your code editor
//
if (process.env.NODE_ENV === "development") {
  window.addEventListener(
    "phx:live_reload:attached",
    ({ detail: reloader }) => {
      // Enable server log streaming to client.
      // Disable with reloader.disableServerLogs()
      reloader.enableServerLogs();
      // A reload the reloader starts does not ask through UnsavedGuard: the
      // draft is on the server and survives it.
      reloader.channel.on("assets_change", allowLiveReload);
      // Open configured PLUG_EDITOR at file:line of the clicked element's HEEx component
      //
      //   * click with "c" key pressed to open at caller location
      //   * click with "d" key pressed to open at function component definition location
      let keyDown;
      window.addEventListener("keydown", (e) => (keyDown = e.key));
      window.addEventListener("keyup", (e) => (keyDown = null));
      window.addEventListener(
        "click",
        (e) => {
          if (keyDown === "c") {
            e.preventDefault();
            e.stopImmediatePropagation();
            reloader.openEditorAtCaller(e.target);
          } else if (keyDown === "d") {
            e.preventDefault();
            e.stopImmediatePropagation();
            reloader.openEditorAtDef(e.target);
          }
        },
        true,
      );
      window.liveReloader = reloader;
    },
  );
}
