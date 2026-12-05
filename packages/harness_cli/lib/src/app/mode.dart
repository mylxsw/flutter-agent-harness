bool useTui(
  bool inputTty,
  bool outputTty,
  bool plain,
  String mode,
  String? term,
) => inputTty && outputTty && !plain && mode == 'auto' && term != 'dumb';
