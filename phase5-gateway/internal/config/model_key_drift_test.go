package config

import (
	"go/ast"
	"go/parser"
	"go/token"
	"maps"
	"path/filepath"
	"strconv"
	"testing"
)

// coordinatorFormulaPath is the coordinator's billing.NormalizeModelKey, the
// single source of truth for model aliases. The gateway is a separate module
// and cannot import it, so this test parses its source and fails when the
// gateway mirror drifts (#2530 5.2).
var coordinatorFormulaPath = filepath.Join("..", "..", "..", "phase4-coordinator", "internal", "billing", "formula.go")

func TestExactModelKeyAliasesMatchCoordinator(t *testing.T) {
	file, err := parser.ParseFile(token.NewFileSet(), coordinatorFormulaPath, nil, 0)
	if err != nil {
		t.Fatalf("parse coordinator alias source: %v", err)
	}
	coordinator := map[string]string{}
	var namespaces []string
	found := false
	ast.Inspect(file, func(n ast.Node) bool {
		switch node := n.(type) {
		case *ast.ValueSpec:
			if len(node.Names) != 1 || node.Names[0].Name != "exactModelKeyAliases" || len(node.Values) != 1 {
				return true
			}
			lit, ok := node.Values[0].(*ast.CompositeLit)
			if !ok {
				t.Fatal("coordinator exactModelKeyAliases is not a map literal")
			}
			found = true
			for _, elt := range lit.Elts {
				kv := elt.(*ast.KeyValueExpr)
				coordinator[unquote(t, kv.Key)] = unquote(t, kv.Value)
			}
		case *ast.FuncDecl:
			if node.Name.Name != "knownModelNamespace" {
				return true
			}
			ast.Inspect(node.Body, func(m ast.Node) bool {
				if clause, ok := m.(*ast.CaseClause); ok {
					for _, expr := range clause.List {
						namespaces = append(namespaces, unquote(t, expr))
					}
				}
				return true
			})
		}
		return true
	})
	if !found || len(coordinator) == 0 {
		t.Fatal("coordinator exactModelKeyAliases not found")
	}
	if !maps.Equal(coordinator, exactModelKeyAliases) {
		for k, v := range coordinator {
			if exactModelKeyAliases[k] != v {
				t.Errorf("gateway alias %q=%q, coordinator %q", k, exactModelKeyAliases[k], v)
			}
		}
		for k, v := range exactModelKeyAliases {
			if _, ok := coordinator[k]; !ok {
				t.Errorf("gateway alias %q=%q missing from coordinator", k, v)
			}
		}
	}
	if len(namespaces) == 0 {
		t.Fatal("coordinator knownModelNamespace cases not found")
	}
	for _, namespace := range namespaces {
		if got := NormalizeModelKey(namespace + "/drift-probe-model"); got != "drift-probe-model" {
			t.Errorf("gateway does not strip coordinator namespace %q: got %q", namespace, got)
		}
	}
}

func unquote(t *testing.T, expr ast.Expr) string {
	t.Helper()
	lit, ok := expr.(*ast.BasicLit)
	if !ok || lit.Kind != token.STRING {
		t.Fatalf("non-string literal in coordinator alias source: %T", expr)
	}
	value, err := strconv.Unquote(lit.Value)
	if err != nil {
		t.Fatalf("unquote %s: %v", lit.Value, err)
	}
	return value
}
