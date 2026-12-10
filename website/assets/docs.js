const platformTabs = document.querySelector(".platform-tabs");
const tabs = [...platformTabs.querySelectorAll('[role="tab"]')];

function selectPlatform(selectedTab) {
  for (const tab of tabs) {
    const selected = tab === selectedTab;
    const panel = document.getElementById(tab.getAttribute("aria-controls"));

    tab.setAttribute("aria-selected", String(selected));
    tab.tabIndex = selected ? 0 : -1;
    panel.hidden = !selected;
  }
}

for (const tab of tabs) {
  const panel = document.getElementById(tab.getAttribute("aria-controls"));
  panel.setAttribute("role", "tabpanel");
  panel.setAttribute("aria-labelledby", tab.id);
  panel.tabIndex = 0;
  tab.addEventListener("click", () => selectPlatform(tab));
}

platformTabs.addEventListener("keydown", (event) => {
  const index = tabs.indexOf(event.target);
  if (index === -1) return;

  let nextTab;
  switch (event.key) {
    case "ArrowLeft":
      nextTab = tabs[(index + tabs.length - 1) % tabs.length];
      break;
    case "ArrowRight":
      nextTab = tabs[(index + 1) % tabs.length];
      break;
    case "Home":
      nextTab = tabs[0];
      break;
    case "End":
      nextTab = tabs.at(-1);
      break;
    default:
      return;
  }

  event.preventDefault();
  selectPlatform(nextTab);
  nextTab.focus();
});

selectPlatform(tabs[0]);
platformTabs.hidden = false;

if (navigator.clipboard?.writeText) {
  for (const button of document.querySelectorAll(".copy-button")) {
    const code = button.closest(".code-block").querySelector("code");
    let resetLabel;

    button.hidden = false;
    button.addEventListener("click", async () => {
      clearTimeout(resetLabel);
      try {
        await navigator.clipboard.writeText(code.textContent);
        button.textContent = "Copied";
      } catch {
        const range = document.createRange();
        range.selectNodeContents(code);
        window.getSelection().removeAllRanges();
        window.getSelection().addRange(range);
        button.textContent = "Text selected";
      }
      resetLabel = setTimeout(() => {
        button.textContent = "Copy";
      }, 2000);
    });
  }
}

const sectionLinks = [...document.querySelectorAll(".docs-nav a")];
const sections = sectionLinks.map((link) => document.querySelector(link.hash));
let activeLink;
let scrollFrame;

function updateSectionNavigation() {
  scrollFrame = undefined;
  const headerBottom = document.querySelector(".site-header").getBoundingClientRect().bottom;
  let currentLink = sectionLinks[0];

  for (const [index, section] of sections.entries()) {
    if (section.getBoundingClientRect().top > headerBottom + 36) break;
    currentLink = sectionLinks[index];
  }

  const page = document.documentElement;
  if (window.scrollY + window.innerHeight >= page.scrollHeight - 2) {
    currentLink = sectionLinks.at(-1);
  }

  if (currentLink !== activeLink) {
    activeLink?.removeAttribute("aria-current");
    currentLink.setAttribute("aria-current", "location");
    activeLink = currentLink;
  }
}

function scheduleNavigationUpdate() {
  scrollFrame ??= requestAnimationFrame(updateSectionNavigation);
}

window.addEventListener("scroll", scheduleNavigationUpdate, { passive: true });
window.addEventListener("resize", scheduleNavigationUpdate);
window.addEventListener("load", scheduleNavigationUpdate);
updateSectionNavigation();
