import { useEffect, useId, useMemo, useRef, useState } from 'react';
import { t } from '../../i18n/index.js';
import { ModalDialog } from '../../shared/ui/ModalDialog.js';
import type { WorkspaceTab } from '../workspaces/workspace-model.js';
import { PaneTabIcon } from './TabStatusIcon.js';

function tabDetail(tab: WorkspaceTab): string {
  if (tab.kind === 'editor') return tab.editor.filePath;
  if (tab.kind === 'web' && URL.canParse(tab.web.url)) return new URL(tab.web.url).hostname;
  return '';
}

export function PaneTabFinder({ tabs, nameOf, selectedId, onSelect, onClose }: {
  tabs: readonly WorkspaceTab[];
  nameOf: (tab: WorkspaceTab) => string;
  selectedId: string | null;
  onSelect: (id: string) => void;
  onClose: () => void;
}) {
  const listId = useId();
  const activeOption = useRef<HTMLDivElement>(null);
  const [query, setQuery] = useState('');
  const [highlight, setHighlight] = useState(selectedId);
  const entries = useMemo(() => tabs.map(tab => ({
    tab, name: nameOf(tab), detail: tabDetail(tab),
  })), [tabs, nameOf]);
  const filter = query.trim().toLocaleLowerCase();
  const matches = entries.filter(({ name, detail }) =>
    !filter || name.toLocaleLowerCase().includes(filter) || detail.toLocaleLowerCase().includes(filter));
  const index = Math.max(0, matches.findIndex(({ tab }) => tab.id === highlight));
  const current = matches[index]?.tab.id;
  const title = t('agency.tabs.find');

  useEffect(() => {
    activeOption.current?.scrollIntoView({ block: 'nearest' });
  }, [current, index]);

  return (
    <ModalDialog title={title} onClose={onClose} closeLabel={t('common.close')} restoreFocus={false} className="wb-tab-finder">
      <div className="agency-field">
        <input
          autoFocus
          role="combobox"
          aria-label={title}
          aria-expanded="true"
          aria-controls={listId}
          aria-autocomplete="list"
          aria-activedescendant={current ? listId + '-' + index : undefined}
          autoComplete="off"
          spellCheck={false}
          placeholder={t('agency.tabs.findHint')}
          value={query}
          onChange={event => {
            setQuery(event.target.value);
            setHighlight(null);
          }}
          onKeyDown={event => {
            if (event.nativeEvent.isComposing || !current) return;
            if (event.key === 'Enter') {
              event.preventDefault();
              onSelect(current);
            } else if (event.key === 'ArrowDown' || event.key === 'ArrowUp') {
              event.preventDefault();
              const delta = event.key === 'ArrowDown' ? 1 : -1;
              setHighlight(matches[(index + delta + matches.length) % matches.length]!.tab.id);
            }
          }}
        />
      </div>
      <div role="listbox" id={listId} aria-label={title}>
        {matches.map(({ tab, name, detail }, i) => (
          <div
            key={tab.id}
            id={listId + '-' + i}
            role="option"
            ref={i === index ? activeOption : undefined}
            aria-selected={i === index}
            aria-current={tab.id === selectedId || undefined}
            onMouseDown={event => event.preventDefault()}
            onClick={() => onSelect(tab.id)}
          >
            <span className="wb-tab-icon" aria-hidden="true">
              <PaneTabIcon kind={tab.kind === 'native' ? tab.session.kind : tab.kind} />
            </span>
            <span className="agency-truncate" title={name}>{name}</span>
            {detail && <small className="agency-truncate" title={detail}>{detail}</small>}
            {tab.id === selectedId && <span aria-hidden="true">✓</span>}
          </div>
        ))}
      </div>
      {!current && <div role="status">{t('agency.tabs.noMatches')}</div>}
    </ModalDialog>
  );
}
