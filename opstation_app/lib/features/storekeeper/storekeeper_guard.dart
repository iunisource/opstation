/// A Storekeeper phone only counts stock, through the count functions. It must
/// never pull or push the org's tables, so the general sync, settings refresh
/// and device checks stand down while this is on. Set by the sign-in code.
class StorekeeperGuard {
  static bool active = false;
}
