import Observation

@Observable
class Store {
    var notes = ["Buy milk", "Call the bank", "Book flights"]
    var selected: Int?
}
