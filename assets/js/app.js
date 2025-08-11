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
import { hooks as colocatedHooks } from "phoenix-colocated/alive_proxy";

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
        tr.classList.remove("bg-blue-100", "dark:bg-blue-800/60", "hover:bg-blue-200", "dark:hover:bg-blue-700/70");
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
        tr.classList.add("bg-blue-100", "dark:bg-blue-800/60", "hover:bg-blue-200", "dark:hover:bg-blue-700/70");
        tr.classList.remove("hover:bg-gray-50", "dark:hover:bg-gray-700");
        
        // Notify server that we expanded a row (for auto-pause)
        this.pushEvent("client_expanded_row", {id: rowId});
      } else {
        detailsDiv.style.display = "none";
        tr.classList.remove("bg-blue-100", "dark:bg-blue-800/60", "hover:bg-blue-200", "dark:hover:bg-blue-700/70");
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
  },
  
  showNotification(type, message) {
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
    
    // Auto remove after 5 seconds
    setTimeout(() => {
      notification.classList.remove('translate-x-0');
      notification.classList.add('translate-x-full');
      setTimeout(() => notification.remove(), 300);
    }, 5000);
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
    Notification: NotificationHook,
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
  if ((key === 'm' || key === 's') && !event.ctrlKey && !event.metaKey && !event.altKey) {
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
