# Copilot Instructions - Land Finder App

## Project Structure & Development
- Source code is in lib/. Do not read build/, .dart_tool/, or platform folders (android/, ios/, web/, macos/, windows/, linux/) unless the task requires it.
- Don't open generated files (*.g.dart, *.freezed.dart) unless the task explicitly requires inspecting them. If you must open one, state the reason before reading it.

## Mermaid Diagrams
When the user asks to create, edit, or visualize a diagram, follow the
instructions in `.github/instructions/mermaid.instructions.md`.

## Flutter & Dart Agent Rules
Adhere to the following practices from the Flutter and Dart teams:

### Code Organization
- Follow Clean Architecture with feature-based organization in `lib/features/`
- Use `lib/core/` for shared business logic and base classes
- Use `lib/shared/` for reusable widgets and UI components
- Centralize routing in `lib/app/`

### Flutter Best Practices
- Use const constructors whenever possible for performance
- Prefer composition over inheritance
- Use immutable widgets and data classes
- Implement proper state management (follow project conventions)
- Keep widgets focused and single-responsibility

### Dart Best Practices
- Follow Dart naming conventions: PascalCase for classes, camelCase for variables/functions, snake_case for files
- Use null-safety and avoid the `!` operator unless safety is guaranteed
- Avoid `print()` - use `dart:developer` log() or the logging package
- Use pattern matching and primary constructors where applicable
- Document public APIs with /// comments

### Code Quality
- Run `flutter analyze` before commits
- Keep lines to 80 characters or fewer
- Use `dart run build_runner build --delete-conflicting-outputs` for code generation
- Test all changes with `flutter test`
- Format code with `flutter format .`

### Git & Commits
- Follow Conventional Commits: feat:, chore:, refactor:, sync:, document:
- Use present tense ("add" not "added", "refactor" not "refactored")
- Keep commits atomic and focused
