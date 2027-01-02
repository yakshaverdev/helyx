// Zero-Node Example Web Surface 2: Ordinary input-heavy interactive Kanban board.
// Exercises keyboard input, focus preservation, scrolling, shell theme tokens, and allowlisted RPCs.

import "./style.css";

type ColumnId = "todo" | "doing" | "done";

interface KanbanCard {
  id: string;
  title: string;
  column: ColumnId;
}

interface KanbanState {
  cards: KanbanCard[];
}

const COLUMNS: Array<{ id: ColumnId; label: string }> = [
  { id: "todo", label: "To Do" },
  { id: "doing", label: "In Progress" },
  { id: "done", label: "Done" },
];

function mountKanban(): void {
  const root = document.getElementById("root");
  if (!root) return;

  root.innerHTML = `
    <div class="kb-shell">
      <div class="kb-composer" role="group" aria-label="Add card">
        <input
          id="kb-input"
          class="kb-input"
          type="text"
          placeholder="Add a card and press Enter..."
          autocomplete="off"
        />
        <select id="kb-col" class="kb-select" aria-label="Initial column">
          <option value="todo">To Do</option>
          <option value="doing">In Progress</option>
          <option value="done">Done</option>
        </select>
        <button type="button" id="kb-add" class="kb-add">Add</button>
      </div>
      <div class="kb-board" id="kb-board"></div>
    </div>
  `;

  const input = document.getElementById("kb-input") as HTMLInputElement;
  const colSelect = document.getElementById("kb-col") as HTMLSelectElement;
  const addBtn = document.getElementById("kb-add") as HTMLButtonElement;
  const board = document.getElementById("kb-board") as HTMLDivElement;

  let cards: KanbanCard[] = [];

  function renderBoard(): void {
    board.innerHTML = "";
    for (const col of COLUMNS) {
      const colEl = document.createElement("section");
      colEl.className = "kb-col";
      colEl.dataset.column = col.id;

      const heading = document.createElement("h2");
      heading.className = "kb-col-title";
      const colCards = cards.filter((c) => c.column === col.id);
      heading.textContent = `${col.label} (${colCards.length})`;
      colEl.appendChild(heading);

      const list = document.createElement("div");
      list.className = "kb-cards";
      for (const card of colCards) {
        const cardEl = document.createElement("article");
        cardEl.className = "kb-card";

        const titleEl = document.createElement("p");
        titleEl.className = "kb-card-title";
        titleEl.textContent = card.title;
        cardEl.appendChild(titleEl);

        const actions = document.createElement("div");
        actions.className = "kb-card-actions";
        const idx = COLUMNS.findIndex((c) => c.id === card.column);

        if (idx > 0) {
          const prev = document.createElement("button");
          prev.type = "button";
          prev.textContent = "←";
          prev.title = `Move to ${COLUMNS[idx - 1].label}`;
          prev.onclick = () => void moveCard(card.id, COLUMNS[idx - 1].id);
          actions.appendChild(prev);
        }
        if (idx < COLUMNS.length - 1) {
          const next = document.createElement("button");
          next.type = "button";
          next.textContent = "→";
          next.title = `Move to ${COLUMNS[idx + 1].label}`;
          next.onclick = () => void moveCard(card.id, COLUMNS[idx + 1].id);
          actions.appendChild(next);
        }

        const del = document.createElement("button");
        del.type = "button";
        del.textContent = "Delete";
        del.onclick = () => void deleteCard(card.id);
        actions.appendChild(del);

        cardEl.appendChild(actions);
        list.appendChild(cardEl);
      }

      colEl.appendChild(list);
      board.appendChild(colEl);
    }
  }

  async function refresh(): Promise<void> {
    const reply = await window.helyx.invoke<KanbanState>("kanban.list");
    cards = Array.isArray(reply?.cards) ? reply.cards : [];
    renderBoard();
  }

  async function moveCard(id: string, column: ColumnId): Promise<void> {
    await window.helyx.invoke("kanban.move", { id, column });
    await refresh();
  }

  async function deleteCard(id: string): Promise<void> {
    await window.helyx.invoke("kanban.delete", { id });
    window.helyx.toast("Deleted card");
    await refresh();
  }

  let adding = false;

  async function addCard(): Promise<void> {
    if (adding) return;
    const title = input.value.trim();
    if (!title) return;
    adding = true;
    input.disabled = true;
    colSelect.disabled = true;
    addBtn.disabled = true;
    try {
      const column = (colSelect.value as ColumnId) || "todo";
      await window.helyx.invoke("kanban.create", { title, column });
      input.value = "";
      window.helyx.toast(`Added "${title}"`);
      await refresh();
    } finally {
      adding = false;
      input.disabled = false;
      colSelect.disabled = false;
      addBtn.disabled = false;
      input.focus();
    }
  }

  addBtn.onclick = () => {
    void addCard();
  };

  input.onkeydown = (ev) => {
    if (ev.isComposing || ev.repeat) return;
    if (ev.key === "Enter") {
      ev.preventDefault();
      void addCard();
    }
  };

  window.helyx.onChange("app.kanban", () => {
    void refresh();
  });

  window.helyx.onTheme((theme) => {
    document.documentElement.dataset.theme = theme.scheme;
  });

  void refresh();
}

mountKanban();
