import React, { useCallback, useEffect, useRef, useState } from 'react';
import type { Terminal } from '@xterm/xterm';
import type { SearchAddon } from '@xterm/addon-search';
import { t } from '../../i18n/index.js';

interface TerminalSearchBarProps {
  terminal: Terminal | null;
  searchAddon: SearchAddon | null;
  initialQuery?: string;
  onClose: () => void;
}

export function centerCurrentMatch(term: Terminal): void {
  const sel = term.getSelectionPosition();
  if (sel) {
    const line = sel.start.y;
    const target = Math.max(0, line - Math.floor(term.rows / 2));
    term.scrollToLine(target);
  }
}

export function TerminalSearchBar({
  terminal,
  searchAddon,
  initialQuery = '',
  onClose,
}: TerminalSearchBarProps): JSX.Element {
  const [query, setQuery] = useState(initialQuery);
  const [resultInfo, setResultInfo] = useState<{ index: number; count: number } | null>(null);
  const inputRef = useRef<HTMLInputElement>(null);
  const searchTimerRef = useRef<number | null>(null);

  const clearPendingSearch = () => {
    if (searchTimerRef.current !== null) {
      window.clearTimeout(searchTimerRef.current);
      searchTimerRef.current = null;
    }
  };

  useEffect(() => () => clearPendingSearch(), []);

  // Focus and select input on mount
  useEffect(() => {
    inputRef.current?.focus();
    inputRef.current?.select();
  }, []);

  // Subscribe to search addon result changes
  useEffect(() => {
    if (!searchAddon) return;
    const disposable = searchAddon.onDidChangeResults?.((results) => {
      if (results) {
        setResultInfo({ index: results.resultIndex, count: results.resultCount });
      } else {
        setResultInfo(null);
      }
    });

    return () => {
      disposable?.dispose();
    };
  }, [searchAddon]);

  // Without highlighting decorations, xterm can return a result without emitting counts.
  const showMatch = useCallback((found: boolean) => {
    if (!found) {
      setResultInfo({ index: -1, count: 0 });
      return;
    }
    setResultInfo(previous => previous?.count === 0 ? null : previous);
    if (terminal) centerCurrentMatch(terminal);
  }, [terminal]);

  useEffect(() => {
    if (searchAddon && initialQuery) {
      showMatch(searchAddon.findNext(initialQuery, { incremental: false }));
    }
  }, [searchAddon, initialQuery, showMatch]);

  const findNext = () => {
    clearPendingSearch();
    if (query && searchAddon) showMatch(searchAddon.findNext(query, { incremental: false }));
  };

  const findPrevious = () => {
    clearPendingSearch();
    if (query && searchAddon) showMatch(searchAddon.findPrevious(query, { incremental: false }));
  };

  const handleQueryChange = (e: React.ChangeEvent<HTMLInputElement>) => {
    const newQuery = e.target.value;
    setQuery(newQuery);
    setResultInfo(null);
    clearPendingSearch();
    if (!searchAddon) return;
    if (!newQuery) {
      searchAddon.clearDecorations?.();
      return;
    }
    searchTimerRef.current = window.setTimeout(() => {
      searchTimerRef.current = null;
      showMatch(searchAddon.findNext(newQuery, { incremental: true }));
    }, 120);
  };

  const handleKeyDown = (e: React.KeyboardEvent<HTMLInputElement>) => {
    if (e.key === 'Enter') {
      e.preventDefault();
      if (e.shiftKey) {
        findPrevious();
      } else {
        if (searchTimerRef.current !== null) findNext();
        // Accept match, close search bar, keep scroll position, return focus to terminal
        onClose();
        terminal?.focus();
      }
    } else if (e.key === 'Escape') {
      e.preventDefault();
      e.stopPropagation();
      clearPendingSearch();
      onClose();
      terminal?.focus();
    } else if (e.key === 'ArrowUp') {
      e.preventDefault();
      findPrevious();
    } else if (e.key === 'ArrowDown') {
      e.preventDefault();
      findNext();
    }
  };

  const handleClose = () => {
    clearPendingSearch();
    searchAddon?.clearDecorations?.();
    onClose();
    terminal?.focus();
  };

  return (
    <div className="wb-terminal-search-bar" role="search" onClick={(e) => e.stopPropagation()}>
      <input
        ref={inputRef}
        type="text"
        className="wb-terminal-search-input"
        placeholder={t('agency.terminal.searchPlaceholder')}
        value={query}
        onChange={handleQueryChange}
        onKeyDown={handleKeyDown}
        aria-label={t('agency.terminal.searchPlaceholder')}
      />
      {query && resultInfo !== null && (
        <span role="status" className="wb-terminal-search-counter">
          {resultInfo.count > 0 ? `${resultInfo.index + 1}/${resultInfo.count}` : t('agency.terminal.noMatches')}
        </span>
      )}
      <button
        type="button"
        className="wb-terminal-search-btn"
        onClick={findPrevious}
        title={t('agency.terminal.searchPrevious')}
        aria-label={t('agency.terminal.searchPrevious')}
        disabled={!query}
      >
        ↑
      </button>
      <button
        type="button"
        className="wb-terminal-search-btn"
        onClick={findNext}
        title={t('agency.terminal.searchNext')}
        aria-label={t('agency.terminal.searchNext')}
        disabled={!query}
      >
        ↓
      </button>
      <button
        type="button"
        className="wb-terminal-search-btn wb-terminal-search-close"
        onClick={handleClose}
        title={t('agency.terminal.searchClose')}
        aria-label={t('agency.terminal.searchClose')}
      >
        ×
      </button>
    </div>
  );
}
