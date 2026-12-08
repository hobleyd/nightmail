import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// Tables in the compose editor: insert from the toolbar, restructure from a
/// right-click (or the toolbar on a phone), drag a column border to resize.
/// The behaviour only exists inside a real engine (checked in Chrome and a
/// WKWebView harness with real mouse events); what is pinned here is the shape
/// that keeps it safe to send — see "Tables in the Compose Editor" in
/// docs/claude/webviews.md.
void main() {
  final editor = File('assets/editor/editor.html').readAsStringSync();

  /// The body of the named top-level JS function, up to the closing brace in
  /// column 1.
  String functionBody(String name) {
    final start = editor.indexOf('\nfunction $name(');
    expect(start, isNot(-1), reason: '$name() is gone from the editor asset');
    final end = editor.indexOf('\n}', start);
    return editor.substring(start, end);
  }

  String constant(String name) {
    final start = editor.indexOf('const $name = ');
    expect(start, isNot(-1), reason: '$name is gone from the editor asset');
    return editor.substring(start, editor.indexOf(';\n', start));
  }

  group('what the recipient sees is inline', () {
    test('borders, padding and wrapping are on the cell itself', () {
      final cell = constant('TABLE_CELL_STYLE');
      expect(cell, contains('border:1px solid #a0a0a0'),
          reason: 'a fixed grey: a theme variable would write dark mode into '
              'the message, and the editor stylesheet never leaves the app');
      expect(cell, contains('overflow-wrap:anywhere'),
          reason: 'a long URL must break inside a narrowed column rather than '
              'spill out of it');
      expect(constant('TABLE_STYLE'), contains('border-collapse:collapse'));
    });

    test('nothing ever sets a row height', () {
      expect(constant('TABLE_CELL_STYLE'), isNot(contains('height')));
      expect(constant('TABLE_STYLE'), isNot(contains('height')));
      final widths = functionBody('_applyColumnWidths');
      expect(widths, contains("cell.style.removeProperty('height')"),
          reason: 'a row has to grow to fit its text');
      expect(widths, contains("cell.removeAttribute('nowrap')"));
      expect(widths, contains("tr.style.removeProperty('height')"));
    });
  });

  group('editing', () {
    test('inserting a table is one undo step with a line after it', () {
      final insert = functionBody('insertTable');
      expect(insert, contains("execCommand('insertHTML'"));
      expect(insert, contains('</tbody></table><div><br></div>'),
          reason: 'a table that ends the body leaves nowhere to type below it');
      expect(insert, contains('<br></td>'),
          reason: 'an empty cell has no height to put the caret in');
    });

    test('columns are counted on a grid, not by cellIndex', () {
      final grid = functionBody('_tableGrid');
      expect(grid, contains('cell.colSpan'));
      expect(grid, contains('cell.rowSpan'));
    });

    test('only the user\'s own tables are restructured', () {
      final editable = functionBody('_isEditableTable');
      expect(editable, contains('_quoteBoundary()'),
          reason: 'a quoted reply is mostly the sender\'s layout tables; '
              'taking the right-click there takes spelling suggestions away '
              'from the whole quote');
      expect(editor, contains("editor.addEventListener('contextmenu'"));
      final menu = editor.substring(
          editor.indexOf("editor.addEventListener('contextmenu'"));
      expect(menu.substring(0, menu.indexOf('\n});')),
          allOf(contains('_isEditableTable('), contains('e.shiftKey')));
      expect(functionBody('_columnBorderAt'), contains('_isEditableTable('));
      expect(functionBody('tableCommand'), contains('_isEditableTable('));
    });

    test('Tab moves between cells and out of the last one', () {
      final tab = functionBody('_tabThroughTable');
      expect(tab, contains('_isEditableTable(table)'),
          reason: 'Tab in a quoted layout table keeps its usual meaning');
      expect(tab, contains('Array.from(table.rows)'),
          reason: 'document order is reading order across spans, and '
              'table.rows leaves out a nested table');
      expect(tab, contains('_quoteBoundary()'),
          reason: 'leaving the last cell must not put the caret in the quote');
      expect(tab, contains("createElement('div')"),
          reason: 'a table that ends the body still needs a line to land on');
      final keydown = editor.substring(editor.indexOf('if (_caretInListItem())'));
      expect(keydown.substring(0, keydown.indexOf("insertHTML', false, '    '")),
          contains('if (_tabThroughTable(e.shiftKey)) return;'),
          reason: 'the cell check runs before the four-space indent');
      final list = functionBody('_caretInListItem');
      expect(list, contains('cell.contains(li)'),
          reason: 'a list inside a cell still nests on Tab');
    });

    test('a new row or column is dressed as its neighbour', () {
      final cell = functionBody('_newTableCell');
      expect(cell, contains('ref.attributes'),
          reason: 'a pasted table draws its borders from <table border=1> or '
              'a class; copying style alone gave the new row a grey border');
      expect(cell, contains('rowspan|colspan'),
          reason: 'spans are the grid\'s business, not the copy\'s');
    });

    test('borders are written on both cells of an edge, side by side', () {
      final set = functionBody('_setEdges');
      expect(set, contains('e.a.style'));
      expect(set, contains('e.z.style'),
          reason: 'with border-collapse either cell\'s border draws the edge');
      expect(set, contains('_writeSideBorders'));
      expect(functionBody('_applyColumnWidths'), contains('_writeSideBorders(cell)'),
          reason: 'a width write re-serialises the style attribute and folds '
              'the sides back into multi-value shorthands');
      expect(functionBody('_writeSideBorders'), contains("'border-' + k + ':'"));
      expect(functionBody('_tableBorderSpec'), isNot(contains('getComputedStyle')),
          reason: 'a computed colour would write the dark theme into the message');
      expect(functionBody('applyBorders'), allOf(
          contains('_isEditableTable('), contains('scheduleChange()')));
    });

    test('table edits are undoable, in order with typing', () {
      final anchor = editor.indexOf('id="undo-anchor"');
      expect(anchor, isNot(-1));
      expect(anchor, lessThan(editor.indexOf('\n<script>')),
          reason: 'the anchor must exist before the script looks it up');
      expect(anchor, lessThan(editor.indexOf('id="editor"')),
          reason: 'outside #editor, or the markers would be sent');
      final push = functionBody('_pushTableUndoStep');
      expect(push, contains("execCommand('insertHTML', false, step.token)"),
          reason: 'insertText coalesces consecutive markers into one undo');
      expect(functionBody('_revertRecords'), contains('insertBefore(n, ref)'),
          reason: 'the same nodes go back: native steps for typing point at them');
      final command = functionBody('tableCommand');
      expect(command, contains('_recordTableEdit('));
      expect(command.indexOf('_deleteTable(table)'),
          lessThan(command.indexOf('_recordTableEdit(')),
          reason: 'deleting the table is native; recording it undoes it twice');
      expect(functionBody('applyBorders'), contains('_recordTableEdit('));
      expect(functionBody('_onColumnResizeEnd'), contains('_colResize.edit.end()'));
      expect(functionBody('setContent'), contains('_tableUndoSteps = []'));
      expect(editor, contains("_scrollHandoffEnabled && !_undoHop"),
          reason: 'the focus hop must not tell a phone host the body was tapped');
    });

    test('every structural change reports the new body', () {
      expect(functionBody('tableCommand'), contains('scheduleChange()'));
      expect(functionBody('_onColumnResizeEnd'), contains('scheduleChange()'));
    });
  });

  group('the menu stays out of the message', () {
    test('it lives outside the contenteditable', () {
      final menu = editor.indexOf('id="table-menu"');
      final body = editor.indexOf('id="editor"');
      expect(menu, isNot(-1));
      expect(menu, lessThan(body),
          reason: 'inside #editor it would be serialised into the message');
    });

    test('loading content or going read-only closes it', () {
      expect(functionBody('setContent'), contains('closeTableMenu()'));
      expect(functionBody('setReadOnly'), contains('closeTableMenu()'));
    });

    test('its items keep the selection', () {
      final ops = RegExp(r'tableCommand\(').allMatches(editor.substring(
          editor.indexOf('id="table-ops"'),
          editor.indexOf('id="color-popup"')));
      expect(ops.length, 7);
      expect(
          RegExp(r'onmousedown="event\.preventDefault\(\); tableCommand')
              .allMatches(editor)
              .length,
          7);
    });
  });
}
