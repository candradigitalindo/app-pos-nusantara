import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

/// Pengaturan perilaku cetak untuk aksi Void & Meja Titipan.
///
/// Bukti audit Void (item, waste titipan, transaksi lunas) dan Titip/Ambil
/// Meja Titipan SELALU dicetak ke printer kasir serta laporan tutup kasir.
/// Pengaturan di sini mengontrol apakah tiket juga dikirim ke printer
/// stasiun Dapur/Bar dan Checker.
class PrintOptions {
  /// Cetak tiket "BATAL / VOID" ke printer Dapur / Bar (sesuai kategori item)
  /// dan Checker saat item di meja tamu dibatalkan.
  final bool printVoidToKitchen;

  /// Cetak slip "TITIP MEJA" & "AMBIL TITIPAN" juga ke printer Checker
  /// (selain printer Kasir yang selalu mencetak).
  final bool printTitipanToChecker;

  const PrintOptions({
    this.printVoidToKitchen = true,
    this.printTitipanToChecker = true,
  });

  PrintOptions copyWith({
    bool? printVoidToKitchen,
    bool? printTitipanToChecker,
  }) =>
      PrintOptions(
        printVoidToKitchen: printVoidToKitchen ?? this.printVoidToKitchen,
        printTitipanToChecker:
            printTitipanToChecker ?? this.printTitipanToChecker,
      );

  Map<String, dynamic> toMap() => {
        'print_void_to_kitchen': printVoidToKitchen,
        'print_titipan_to_checker': printTitipanToChecker,
      };

  factory PrintOptions.fromMap(Map<String, dynamic> m) => PrintOptions(
        printVoidToKitchen: m['print_void_to_kitchen'] as bool? ?? true,
        printTitipanToChecker: m['print_titipan_to_checker'] as bool? ?? true,
      );
}

class PrintOptionsService {
  static final PrintOptionsService instance = PrintOptionsService._();
  PrintOptionsService._();

  static const _prefKey = 'print_options_v1';

  Future<PrintOptions> load() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(_prefKey);
      if (raw == null || raw.isEmpty) return const PrintOptions();
      final decoded = jsonDecode(raw);
      if (decoded is Map<String, dynamic>) {
        return PrintOptions.fromMap(decoded);
      }
      if (decoded is Map) {
        return PrintOptions.fromMap(decoded.cast<String, dynamic>());
      }
    } catch (_) {}
    return const PrintOptions();
  }

  Future<void> save(PrintOptions options) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_prefKey, jsonEncode(options.toMap()));
  }
}
