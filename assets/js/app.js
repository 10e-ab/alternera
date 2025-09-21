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
import { hooks as colocatedHooks } from "phoenix-colocated/reactive_proxy";

// Simple hook to load saved filters when LiveView mounts fresh
const FilterPersistenceHook = {
  mounted() {
    // Only load from sessionStorage if URL has no query params
    const hasUrlParams = window.location.search.length > 1;
    if (hasUrlParams) return; // URL params take precedence
    
    const savedState = sessionStorage.getItem('proxyMonitorFilters');
    if (!savedState) return;
    
    try {
      const filterState = JSON.parse(savedState);
      const params = new URLSearchParams();
      
      // Convert saved state to URL params and navigate
      Object.entries(filterState).forEach(([key, value]) => {
        if (key === 'methods' && Array.isArray(value) && value.length > 0) {
          value.forEach(method => params.append('methods[]', method));
        } else if (value && value !== '' && value !== '100' && key !== 'methods') {
          params.set(key, value);
        }
      });
      
      if (params.toString()) {
        const newUrl = '/monitor?' + params.toString();
        console.log('Loading saved filters from sessionStorage:', newUrl);
        window.history.replaceState(null, '', newUrl);
        // Trigger a page reload to pick up the new URL params
        window.location.reload();
      }
    } catch (error) {
      console.error('Error loading saved filters:', error);
      sessionStorage.removeItem('proxyMonitorFilters');
    }
  }
};

// Download hook to handle file downloads from LiveView
const DownloadHook = {
  mounted() {
    this.handleEvent("download", ({ content, filename, content_type }) => {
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

import topbar from "../vendor/topbar";
import MishkaComponents from "../vendor/mishka_components.js";

// Hook to handle body display and prettification
const BodyDisplay = {
  mounted() {
    
    // Check if content is already prettified from server-side render
    const isPrettifiedAttr = this.el.dataset.isPrettified;
    this.isPrettified = isPrettifiedAttr === 'true';
    
    
    if (this.isPrettified) {
      // Content is already prettified, we need to get the original from data attribute
      this.originalContent = this.el.dataset.originalContent || this.el.innerHTML;
      this.prettifiedContent = this.el.innerHTML;
    } else {
      // Content is raw, store it as original
      this.originalContent = this.el.innerHTML;
      this.prettifiedContent = null;
    }
    
    this.originalTextContent = this.el.textContent;
    this.isExpanded = false;
    
    // Check if there's nested JSON from data attribute
    const hasNestedAttr = this.el.dataset.hasNested;
    this.hasNested = hasNestedAttr === 'true';
    
    
    this.handleEvent("update_body_display", (payload) => {
      
      if (payload.body_id === this.el.id) {
        
        const container = this.el.parentElement;
        
        if (payload.is_expanded) {
          // Handle expanded nested JSON
          if (!this.isPrettified) {
            this.originalContent = this.el.innerHTML;
            this.originalTextContent = this.el.textContent;
          }
          this.el.innerHTML = payload.content;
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
            }
          }
          
        } else if (payload.is_prettified && !this.isExpanded) {
          // Handle regular prettification
          
          if (payload.content) {
            // Server sent new prettified content
            if (!this.isPrettified) {
              this.originalContent = this.el.innerHTML;
              this.originalTextContent = this.el.textContent;
            }
            
            this.el.innerHTML = payload.content;
            this.prettifiedContent = payload.content;
          } else {
            // Server just sent toggle command, restore from stored prettified content
            
            if (this.prettifiedContent) {
              this.el.innerHTML = this.prettifiedContent;
            } else {
            }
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
          
          this.el.innerHTML = this.originalContent;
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
              // Hide it since we're back to original
              btn.style.display = 'none';
            }
          });
        } else {
          // Unhandled case - log for debugging
          console.warn("[DEBUG BodyDisplay] Unhandled payload state:", {
            is_prettified: payload.is_prettified,
            is_expanded: payload.is_expanded,
            is_collapsed: payload.is_collapsed,
            body_id: payload.body_id
          });
        }
      }
    });
  },
  
  destroyed() {
  },
  
  updated() {
    // Check if prettified state changed in data attribute
    const isPrettifiedAttr = this.el.dataset.isPrettified;
    const wasPrettified = this.isPrettified;
    this.isPrettified = isPrettifiedAttr === 'true';
    
    if (wasPrettified !== this.isPrettified) {
    }
  }
};

// Hook to handle row expansion in Applied Rules view
const RuleRowExpander = {
  mounted() {
    // Handle click events on rows
    this.el.addEventListener("click", (e) => {
      // Check if we clicked on the collapse button
      const collapseBtn = e.target.closest(".collapse-btn");

      if (collapseBtn) {
        // Handle collapse button click
        const tr = collapseBtn.closest("tr");
        const detailsDiv = tr.querySelector(".row-details");
        const rowId = tr.getAttribute("data-row-id");

        detailsDiv.style.display = "none";
        tr.classList.remove("bg-gray-50", "dark:bg-gray-700", "ring-1", "ring-gray-300", "dark:ring-gray-600", "border-l-2", "border-gray-300", "dark:border-gray-600");
        tr.classList.add("hover:bg-gray-50", "dark:hover:bg-gray-700/50", "border-l-2", "border-transparent", "hover:border-gray-300", "dark:hover:border-gray-600");

        // Notify server
        this.pushEvent("client_collapsed_rule", {id: rowId});
        return;
      }

      // Check if we clicked on the main row content
      const mainRowContent = e.target.closest(".main-row-content");
      if (!mainRowContent) return;

      // Find the parent tr
      const tr = mainRowContent.closest("tr");
      if (!tr) return;

      const rowId = tr.getAttribute("data-row-id");
      if (!rowId) return;

      // Find the details div within this row
      const detailsDiv = tr.querySelector(".row-details");
      if (!detailsDiv) return;

      // Toggle visibility
      if (detailsDiv.style.display === "none" || detailsDiv.style.display === "") {
        detailsDiv.style.display = "block";
        tr.classList.add("bg-gray-50", "dark:bg-gray-700", "ring-1", "ring-gray-300", "dark:ring-gray-600", "border-l-2", "border-gray-300", "dark:border-gray-600");
        tr.classList.remove("hover:bg-gray-50", "dark:hover:bg-gray-700/50", "border-transparent", "hover:border-gray-300", "dark:hover:border-gray-600");

        // Notify server that we expanded a row
        this.pushEvent("client_expanded_rule", {id: rowId});
      } else {
        detailsDiv.style.display = "none";
        tr.classList.remove("bg-gray-50", "dark:bg-gray-700", "ring-1", "ring-gray-300", "dark:ring-gray-600", "border-l-2", "border-gray-300", "dark:border-gray-600");
        tr.classList.add("hover:bg-gray-50", "dark:hover:bg-gray-700/50", "border-l-2", "border-transparent", "hover:border-gray-300", "dark:hover:border-gray-600");

        // Notify server that we collapsed a row
        this.pushEvent("client_collapsed_rule", {id: rowId});
      }
    });
  }
};

// Hook to handle row expansion in the monitoring view
const RowExpander = {
  mounted() {
    // Handle click events on rows
    this.el.addEventListener("click", (e) => {
      // Check if we clicked on the collapse button
      const collapseBtn = e.target.closest(".collapse-btn");
      
      if (collapseBtn) {
        // Handle collapse button click
        const tr = collapseBtn.closest("tr");
        const detailsDiv = tr.querySelector(".row-details");
        const rowId = tr.getAttribute("data-row-id");
        
        detailsDiv.style.display = "none";
        tr.classList.remove("bg-white", "dark:bg-gray-800");
        tr.classList.add("hover:bg-gray-50", "dark:hover:bg-gray-700");
        
        // Notify server
        this.pushEvent("client_collapsed_row", {id: rowId});
        return;
      }
      
      // Check if we clicked on the main row content
      const mainRowContent = e.target.closest(".main-row-content");
      if (!mainRowContent) return;
      
      // Find the parent tr
      const tr = mainRowContent.closest("tr");
      if (!tr) return;
      
      const rowId = tr.getAttribute("data-row-id");
      if (!rowId) return;
      
      // Find the details div within this row
      const detailsDiv = tr.querySelector(".row-details");
      if (!detailsDiv) return;
      
      // Toggle visibility
      if (detailsDiv.style.display === "none" || detailsDiv.style.display === "") {
        detailsDiv.style.display = "block";
        tr.classList.add("bg-white", "dark:bg-gray-800");
        tr.classList.remove("hover:bg-gray-50", "dark:hover:bg-gray-700");
        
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
        tr.classList.remove("bg-white", "dark:bg-gray-800");
        tr.classList.add("hover:bg-gray-50", "dark:hover:bg-gray-700");
        
        // Notify server that we collapsed a row (for auto-pause)
        this.pushEvent("client_collapsed_row", {id: rowId});
      }
    });
  }
};

// Notification Hook for showing toast notifications
const NotificationHook = {
  mounted() {
    this.handleEvent("notification", (payload) => {
      this.showNotification(payload.type, payload.message);
    });
    
    // Monitor Phoenix connection status
    window.addEventListener("phx:page-loading-start", () => {
      // Don't show notification for normal page navigation
    });
    
    window.addEventListener("phx:page-loading-stop", () => {
      // Page loaded successfully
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
  },
  
  showNotification(type, message, persist = false) {
    // Create notification element
    const notification = document.createElement('div');
    notification.className = `fixed top-4 right-4 p-4 rounded-md shadow-lg z-50 max-w-md transform transition-all duration-300 translate-x-full`;
    
    // Set color based on type
    const colors = {
      success: 'bg-green-500 text-white',
      error: 'bg-red-500 text-white',
      info: 'bg-blue-500 text-white',
      warning: 'bg-yellow-500 text-white'
    };
    
    notification.className += ` ${colors[type] || colors.info}`;
    
    // Add content
    notification.innerHTML = `
      <div class="flex items-start">
        <div class="flex-1">
          <p class="text-sm font-medium">${message}</p>
        </div>
        <button class="ml-4 text-white hover:text-gray-200" onclick="this.parentElement.parentElement.remove()">
          <svg class="w-4 h-4" fill="none" stroke="currentColor" viewBox="0 0 24 24">
            <path stroke-linecap="round" stroke-linejoin="round" stroke-width="2" d="M6 18L18 6M6 6l12 12"></path>
          </svg>
        </button>
      </div>
    `;
    
    // Add to page
    document.body.appendChild(notification);
    
    // Animate in
    setTimeout(() => {
      notification.classList.remove('translate-x-full');
      notification.classList.add('translate-x-0');
    }, 10);
    
    // Only auto-remove if not persistent
    if (!persist) {
      setTimeout(() => {
        notification.classList.remove('translate-x-0');
        notification.classList.add('translate-x-full');
        setTimeout(() => notification.remove(), 300);
      }, 5000);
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
      if (this.el.dataset.copyText) {
        // Direct text provided
        textContent = this.el.dataset.copyText;
      } else if (this.el.dataset.copySelector) {
        // Find element by selector and copy its content
        const targetElement = document.querySelector(this.el.dataset.copySelector);
        if (targetElement) {
          textContent = targetElement.textContent || targetElement.innerText;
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
            // Show success feedback
            const originalHTML = this.el.innerHTML;
            this.el.innerHTML = '<svg class="w-4 h-4" fill="currentColor" viewBox="0 0 20 20"><path fill-rule="evenodd" d="M16.707 5.293a1 1 0 010 1.414l-8 8a1 1 0 01-1.414 0l-4-4a1 1 0 011.414-1.414L8 12.586l7.293-7.293a1 1 0 011.414 0z" clip-rule="evenodd"></path></svg>';
            
            setTimeout(() => {
              this.el.innerHTML = originalHTML;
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

// Modal Hook to handle reactive show/hide
const ModalHook = {
  mounted() {
    this.handleUpdated();
  },
  
  updated() {
    this.handleUpdated();
  },
  
  handleUpdated() {
    const show = this.el.dataset.show === "true";
    const isHidden = this.el.classList.contains("hidden");
    
    if (show && isHidden) {
      // Show the modal
      this.showModal();
    } else if (!show && !isHidden) {
      // Hide the modal
      this.hideModal();
    }
  },
  
  showModal() {
    const id = this.el.id;
    const bgEl = document.getElementById(`${id}-bg`);
    const containerEl = document.getElementById(`${id}-container`);
    
    // Show modal
    this.el.classList.remove("hidden");
    
    // Animate background
    if (bgEl) {
      bgEl.classList.add("opacity-100");
      bgEl.classList.remove("opacity-0");
    }
    
    // Animate container
    if (containerEl) {
      setTimeout(() => {
        containerEl.classList.remove("opacity-0", "translate-y-4", "sm:translate-y-0", "sm:scale-95");
        containerEl.classList.add("opacity-100", "translate-y-0", "sm:scale-100");
      }, 50);
    }
    
    // Add overflow hidden to body
    document.body.classList.add("overflow-hidden");
    
    // Focus first focusable element
    const contentEl = document.getElementById(`${id}-content`);
    if (contentEl) {
      const focusable = contentEl.querySelector('button, [href], input, select, textarea, [tabindex]:not([tabindex="-1"])');
      if (focusable) {
        focusable.focus();
      }
    }
  },
  
  hideModal() {
    const id = this.el.id;
    const bgEl = document.getElementById(`${id}-bg`);
    const containerEl = document.getElementById(`${id}-container`);
    
    // Animate container
    if (containerEl) {
      containerEl.classList.add("opacity-0", "translate-y-4", "sm:translate-y-0", "sm:scale-95");
      containerEl.classList.remove("opacity-100", "translate-y-0", "sm:scale-100");
    }
    
    // Animate background
    if (bgEl) {
      bgEl.classList.remove("opacity-100");
      bgEl.classList.add("opacity-0");
    }
    
    // Hide modal after animation
    setTimeout(() => {
      this.el.classList.add("hidden");
    }, 300);
    
    // Remove overflow hidden from body
    document.body.classList.remove("overflow-hidden");
  }
};

const csrfToken = document
  .querySelector("meta[name='csrf-token']")
  .getAttribute("content");
const liveSocket = new LiveSocket("/live", Socket, {
  longPollFallbackMs: 2500,
  params: {
    _csrf_token: csrfToken,
  },
  hooks: {
    ...colocatedHooks,
    ...MishkaComponents,
    FilterPersistence: FilterPersistenceHook,
    Download: DownloadHook,
    RowExpander: RowExpander,
    RuleRowExpander: RuleRowExpander,
    BodyDisplay: BodyDisplay,
    Notification: NotificationHook,
    CopyContent: CopyContent,
    Modal: ModalHook,
  },
});
// Show progress bar on live navigation and form submits
topbar.config({
  barColors: {
    0: "#29d",
  },
  shadowColor: "rgba(0, 0, 0, .3)",
});
window.addEventListener("phx:page-loading-start", (_info) => topbar.show(300));
window.addEventListener("phx:page-loading-stop", (_info) => topbar.hide());
// connect if there are any LiveViews on the page
liveSocket.connect();
// expose liveSocket on window for web console debug logs and latency simulation:
// >> liveSocket.enableDebug()
// >> liveSocket.enableLatencySim(1000)  // enabled for duration of browser session
// >> liveSocket.disableLatencySim()
window.liveSocket = liveSocket;

// Keyboard shortcuts for navigation
window.addEventListener("keydown", function(event) {
  // Don't trigger shortcuts when user is typing in form fields
  const activeElement = document.activeElement;
  const isInputField = activeElement && (
    activeElement.tagName === 'INPUT' || 
    activeElement.tagName === 'TEXTAREA' || 
    activeElement.isContentEditable ||
    activeElement.tagName === 'SELECT'
  );
  
  if (isInputField) {
    return;
  }

  // Handle navigation shortcuts
  const key = event.key.toLowerCase();
  if ((key === 'm' || key === 's' || key === 'h') && !event.ctrlKey && !event.metaKey && !event.altKey) {
    console.log('Keyboard shortcut triggered:', key); // Debug log
    event.preventDefault();
    
    // Filter state is now persisted in URL parameters automatically
    
    // Find and click the navigation links to trigger Phoenix LiveView navigation
    if (key === 'm' && !window.location.pathname.includes('/monitor')) {
      // If we're navigating back to monitor from another page, preserve filter state
      const savedFilters = sessionStorage.getItem('proxyMonitorFilters');
      let targetUrl = '/monitor';
      
      if (savedFilters) {
        try {
          const filters = JSON.parse(savedFilters);
          const params = new URLSearchParams();
          
          // Add non-empty filter values to URL params
          Object.entries(filters).forEach(([key, value]) => {
            if (key === 'methods' && Array.isArray(value) && value.length > 0) {
              value.forEach(method => params.append('methods[]', method));
            } else if (value && value !== '' && value !== '100' && key !== 'methods') {
              params.set(key, value);
            }
          });
          
          if (params.toString()) {
            targetUrl += '?' + params.toString();
          }
        } catch (e) {
          console.warn('Error parsing saved filters:', e);
        }
      }
      
      // Use window.location instead of clicking link to preserve query params
      window.location.href = targetUrl;
      console.log('Navigating to monitor with filters:', targetUrl);
      
    } else if (key === 's' && !window.location.pathname.includes('/settings')) {
      // Save current filter state if on monitor page
      if (window.location.pathname.includes('/monitor')) {
        const currentParams = new URLSearchParams(window.location.search);
        const filterState = {};
        
        // Save current URL parameters to sessionStorage
        currentParams.forEach((value, key) => {
          if (key === 'methods[]') {
            if (!filterState.methods) filterState.methods = [];
            filterState.methods.push(value);
          } else {
            filterState[key] = value;
          }
        });
        
        if (Object.keys(filterState).length > 0) {
          sessionStorage.setItem('proxyMonitorFilters', JSON.stringify(filterState));
          console.log('Saved filter state for later:', filterState);
        }
      }
      
      const settingsLink = document.querySelector('a[href="/settings"]');
      console.log('Settings link found:', settingsLink); // Debug log
      if (settingsLink) {
        settingsLink.click();
      }
    } else if (key === 'h' && !window.location.pathname.includes('/search')) {
      // Navigate to search page
      const searchLink = document.querySelector('a[href="/search"]');
      console.log('Search link found:', searchLink); // Debug log
      if (searchLink) {
        searchLink.click();
      }
    }
  }
});

// Filter persistence is now handled entirely by LiveView using URL parameters
// But we need to handle navigation link clicks to preserve state

// Handle navigation link clicks
document.addEventListener('DOMContentLoaded', function() {
  // Handle monitor link clicks
  document.addEventListener('click', function(e) {
    const target = e.target.closest('a[href="/monitor"]');
    if (target && !window.location.pathname.includes('/monitor')) {
      e.preventDefault();
      
      // If we're navigating back to monitor from another page, preserve filter state
      const savedFilters = sessionStorage.getItem('proxyMonitorFilters');
      let targetUrl = '/monitor';
      
      if (savedFilters) {
        try {
          const filters = JSON.parse(savedFilters);
          const params = new URLSearchParams();
          
          // Add non-empty filter values to URL params
          Object.entries(filters).forEach(([key, value]) => {
            if (key === 'methods' && Array.isArray(value) && value.length > 0) {
              value.forEach(method => params.append('methods[]', method));
            } else if (value && value !== '' && value !== '100' && key !== 'methods') {
              params.set(key, value);
            }
          });
          
          if (params.toString()) {
            targetUrl += '?' + params.toString();
          }
        } catch (e) {
          console.warn('Error parsing saved filters:', e);
        }
      }
      
      console.log('Monitor link clicked, navigating to:', targetUrl);
      window.location.href = targetUrl;
    }
    
    // Handle settings link clicks - save current state if on monitor page
    const settingsTarget = e.target.closest('a[href="/settings"]');
    if (settingsTarget && window.location.pathname.includes('/monitor')) {
      const currentParams = new URLSearchParams(window.location.search);
      const filterState = {};
      
      // Save current URL parameters to sessionStorage
      currentParams.forEach((value, key) => {
        if (key === 'methods[]') {
          if (!filterState.methods) filterState.methods = [];
          filterState.methods.push(value);
        } else {
          filterState[key] = value;
        }
      });
      
      if (Object.keys(filterState).length > 0) {
        sessionStorage.setItem('proxyMonitorFilters', JSON.stringify(filterState));
        console.log('Settings link clicked, saved filter state:', filterState);
      }
    }
  });
});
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
